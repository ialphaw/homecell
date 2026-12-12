package app.tether.relay

import org.json.JSONObject

/** Builds Bark notification payloads and their relay wire frames. */
object RelayPush {
    /** The Bark call-ring JSON: says only that a call is ringing (no name, no number), plus the SIM on two-SIM phones. */
    fun ring(simLabel: String?): String = JSONObject()
        .put("title", TITLE)
        .put("body", if (simLabel == null) "Incoming call" else "Incoming call · $simLabel")
        .put("call", "1")
        .put("level", "timeSensitive")
        .put("sound", "minuet")
        .put("url", OPEN_URL)
        .put("group", "calls")
        .put("isArchive", "0")
        .toString()

    /** Creates an unencrypted relay frame that deletes a previously sent call notification. */
    fun deleteFrame(id: String, device: String, nid: String): String = JSONObject()
        .put("t", "push")
        .put("id", id)
        .put("device", device)
        .put("nid", nid)
        .put("delete", true)
        .put("force", true)
        .toString()

    /** The Bark SMS JSON: "New message", plus a detected one-time code (body and `copy`); never the sender or text. */
    fun sms(text: String): String {
        val code = oneTimeCode(text)
        return JSONObject()
            .put("title", TITLE)
            .put("body", if (code == null) "New message" else "New message · code $code")
            .put("group", "sms")
            .put("url", OPEN_URL)
            .put("level", "timeSensitive")
            .apply { code?.let { put("copy", it) } }
            .toString()
    }

    /** The test push the Relay screens send: its own text under the same title. */
    fun test(body: String): String = JSONObject()
        .put("title", TITLE)
        .put("body", body)
        .put("group", "sms")
        .put("url", OPEN_URL)
        .put("level", "timeSensitive")
        .toString()

    /** Returns the first standalone 4–8 digit code as ASCII digits, or null when none is present. */
    fun oneTimeCode(text: String): String? {
        val match = OTP_PATTERN.find(text)?.value ?: return null
        return buildString(match.length) {
            for (digit in match) {
                append(
                    when (digit) {
                        in '۰'..'۹' -> ('0'.code + digit.code - '۰'.code).toChar()
                        in '٠'..'٩' -> ('0'.code + digit.code - '٠'.code).toChar()
                        else -> digit
                    },
                )
            }
        }
    }

    /** Creates a relay push frame with an optional plaintext Bark notification id. */
    fun frame(
        id: String,
        device: String,
        sealed: BarkCrypto.Sealed,
        force: Boolean,
        nid: String? = null,
    ): String = JSONObject()
        .put("t", "push")
        .put("id", id)
        .put("device", device)
        .put("ct", sealed.ct)
        .put("iv", sealed.iv)
        .apply {
            if (nid != null) put("nid", nid)
            if (force) put("force", true)
        }
        .toString()

    private const val TITLE = "Cellular"
    private const val OPEN_URL = "tether://open"
    private val OTP_PATTERN = Regex(
        "(?<![0-9\\u06F0-\\u06F9\\u0660-\\u0669])[0-9\\u06F0-\\u06F9\\u0660-\\u0669]{4,8}(?![0-9\\u06F0-\\u06F9\\u0660-\\u0669])",
    )
}

/** Tracks only ringing notifications confirmed sent by Bark; pending pushes are not clearable yet. */
internal class RelayCallPushTracker {
    private val lock = Any()
    private val active = mutableSetOf<String>()
    private val pending = mutableSetOf<String>()
    private val sent = mutableSetOf<String>()

    fun ringing(
        cid: String,
        request: (onResult: (Boolean) -> Unit) -> Boolean,
        clear: (nid: String) -> Unit,
    ) {
        val shouldRequest = synchronized(lock) {
            active.add(cid)
            cid !in sent && pending.add(cid)
        }
        if (!shouldRequest) return

        val accepted = try {
            request { wasSent ->
                val clearNow = synchronized(lock) {
                    pending.remove(cid)
                    if (!wasSent) return@synchronized false
                    if (cid in active) {
                        sent.add(cid)
                        false
                    } else {
                        true
                    }
                }
                if (clearNow) clear("call-$cid")
            }
        } catch (failure: Throwable) {
            synchronized(lock) { pending.remove(cid) }
            throw failure
        }
        if (!accepted) synchronized(lock) { pending.remove(cid) }
    }

    fun finished(cid: String, clear: (nid: String) -> Unit) {
        val shouldClear = synchronized(lock) {
            active.remove(cid)
            sent.remove(cid)
        }
        if (shouldClear) clear("call-$cid")
    }
}
