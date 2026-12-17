package app.tether.report

import java.io.File
import java.io.FileOutputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import org.json.JSONArray
import org.json.JSONObject

/** A scrubbed, persistent record of app failures. */
data class ProblemEntry(
    val t: Long,
    val first: Long,
    val sev: String,
    val code: String,
    val msg: String,
    val n: Int,
) {
    internal fun json(): JSONObject = JSONObject()
        .put("t", t).put("first", first).put("sev", sev).put("code", code).put("msg", msg).put("n", n)

    companion object {
        internal fun from(json: JSONObject): ProblemEntry? {
            val sev = json.optString("sev")
            val code = json.optString("code")
            val msg = json.optString("msg")
            if (sev !in setOf("error", "warn") || !ProblemLog.validCode(code) || msg.length > ProblemLog.MAX_MESSAGE_CHARS) return null
            return ProblemEntry(
                t = json.optLong("t", -1).takeIf { it >= 0 } ?: return null,
                first = json.optLong("first", -1).takeIf { it >= 0 } ?: return null,
                sev = sev,
                code = code,
                msg = msg,
                n = json.optInt("n", 0).coerceAtLeast(1),
            )
        }
    }
}

/** Keeps the newest scrubbed problem entries and upload watermarks in one atomically replaced file. */
class ProblemLog(private val file: File, private val clock: () -> Long = System::currentTimeMillis) {
    private var entries = ArrayList<ProblemEntry>()
    var uploadedThrough: Long = 0L
        private set
    var lastUploadAt: Long = 0L
        private set

    init {
        runCatching { readState() }
        val before = entries.size
        prune(clock())
        if (entries.size != before) save()
    }

    @Synchronized fun record(sev: String, code: String, msg: String): ProblemEntry {
        require(sev == "error" || sev == "warn") { "Invalid problem severity" }
        require(validCode(code)) { "Invalid problem code" }
        val safeMsg = scrub(msg).take(MAX_MESSAGE_CHARS)
        val now = nextTimestamp(clock())
        prune(now)
        val existing = entries.indexOfLast {
            it.code == code && it.msg == safeMsg && now >= it.first && now - it.first < DEDUPE_WINDOW_MS
        }
        val entry = if (existing >= 0) {
            entries[existing].copy(t = now, sev = sev, n = entries[existing].n + 1).also { entries[existing] = it }
        } else {
            ProblemEntry(now, now, sev, code, safeMsg, 1).also(entries::add)
        }
        entries.sortBy(ProblemEntry::t)
        while (entries.size > MAX_ENTRIES) entries.removeAt(0)
        save()
        return entry
    }

    /** Entries newer than [since] that have not already been marked uploaded. */
    @Synchronized fun pending(since: Long = uploadedThrough): List<ProblemEntry> =
        entries.filter { it.t > maxOf(since, uploadedThrough) }.sortedBy(ProblemEntry::t)

    /** Marks entries through their greatest included event time and stores the successful upload time. */
    @Synchronized fun markUploaded(upTo: Long) {
        uploadedThrough = maxOf(uploadedThrough, upTo)
        lastUploadAt = clock()
        save()
    }

    @Synchronized fun all(): List<ProblemEntry> = entries.sortedBy(ProblemEntry::t)

    @Synchronized fun tail(count: Int): List<ProblemEntry> = entries.sortedBy(ProblemEntry::t).takeLast(count.coerceAtLeast(0))

    @Synchronized fun hasRecent(code: String, timestamp: Long, toleranceMs: Long): Boolean = entries.any {
        it.code == code && kotlin.math.abs(it.t - timestamp) <= toleranceMs
    }

    private fun nextTimestamp(now: Long): Long = maxOf(now, (entries.maxOfOrNull(ProblemEntry::t) ?: 0L) + 1, uploadedThrough + 1)

    private fun prune(now: Long) {
        entries.removeAll { now >= it.t && now - it.t > MAX_AGE_MS }
    }

    private fun readState() {
        if (!file.isFile) return
        val root = JSONObject(file.readText(Charsets.UTF_8))
        uploadedThrough = root.optLong("uploadedThrough", 0L).coerceAtLeast(0L)
        lastUploadAt = root.optLong("lastUploadAt", 0L).coerceAtLeast(0L)
        val saved = root.optJSONArray("entries") ?: JSONArray()
        for (index in 0 until saved.length()) {
            ProblemEntry.from(saved.optJSONObject(index) ?: continue)?.let(entries::add)
        }
        entries.sortBy(ProblemEntry::t)
        while (entries.size > MAX_ENTRIES) entries.removeAt(0)
    }

    private fun save() {
        val parent = file.absoluteFile.parentFile ?: return
        if (!parent.exists() && !parent.mkdirs()) throw IllegalStateException("Cannot create problem-log directory")
        val root = JSONObject()
            .put("uploadedThrough", uploadedThrough)
            .put("lastUploadAt", lastUploadAt)
            .put("entries", JSONArray().apply { entries.forEach { put(it.json()) } })
        val temp = File(parent, file.name + ".tmp")
        FileOutputStream(temp).use { output ->
            output.write(root.toString().toByteArray(Charsets.UTF_8))
            output.fd.sync()
        }
        try {
            Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(temp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }

    companion object {
        const val MAX_ENTRIES = 500
        const val MAX_MESSAGE_CHARS = 200
        const val MAX_AGE_MS = 30L * 24 * 60 * 60 * 1000
        const val DEDUPE_WINDOW_MS = 60L * 60 * 1000
        private val NUMBER = Regex("\\+?\\d(?:[\\d -]*\\d){4,}")
        private val CODE = Regex("[a-z][a-z0-9_]*(?:\\.[a-z][a-z0-9_]*)*")

        internal fun validCode(code: String): Boolean = code.length <= 80 && CODE.matches(code)

        internal fun scrub(msg: String): String = NUMBER.replace(msg) { match ->
            if (match.value.count(Char::isDigit) >= 5) "#" else match.value
        }
    }
}

/** The serialized diagnostics envelope, limited before it is sent over the relay. */
object ProblemUploadBody {
    const val MAX_ENTRIES = 200
    const val MAX_BYTES = 32 * 1024

    data class Built(val json: String, val entries: List<ProblemEntry>, val upTo: Long)

    fun build(app: String, sent: Long, entries: List<ProblemEntry>): Built {
        val selected = ArrayList<ProblemEntry>(minOf(entries.size, MAX_ENTRIES))
        for (entry in entries.take(MAX_ENTRIES)) {
            selected += entry
            if (encode(app.take(300), sent, selected).toByteArray(Charsets.UTF_8).size > MAX_BYTES) {
                selected.removeAt(selected.lastIndex)
                break
            }
        }
        return Built(
            json = encode(app.take(300), sent, selected),
            entries = selected.toList(),
            upTo = selected.lastOrNull()?.t ?: 0L,
        )
    }

    private fun encode(app: String, sent: Long, entries: List<ProblemEntry>): String = JSONObject()
        .put("app", app).put("sent", sent)
        .put("entries", JSONArray().apply { entries.forEach { put(it.json()) } })
        .toString()
}
