package app.tether.report

import app.tether.relay.RelayConfig
import app.tether.relay.RelayStore
import app.tether.relay.RelayTls
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/** Uploads the phone's changed problem entries once a day, including an empty heartbeat. */
class ProblemUploader(
    private val problems: ProblemLog,
    private val store: RelayStore,
    private val http: OkHttpClient,
    private val appDescriptor: () -> String,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val uploading = AtomicBoolean(false)

    /** Safe to call from link-up and the existing Hub periodic task. */
    fun maybeUpload() {
        if (!uploading.compareAndSet(false, true)) return
        Thread({
            try {
                uploadIfDue()
            } finally {
                uploading.set(false)
            }
        }, "problem-upload").apply { isDaemon = true }.start()
    }

    private fun uploadIfDue() {
        val now = clock()
        if (problems.lastUploadAt > 0 && now - problems.lastUploadAt < DAY_MS) return
        val config = store.savedConfig ?: return
        try {
            val pending = problems.pending(problems.uploadedThrough)
            val body = ProblemUploadBody.build(appDescriptor(), now, pending)
            if (pending.isNotEmpty() && body.entries.isEmpty()) {
                uploadFailed()
                return
            }
            val request = Request.Builder()
                .url(diagUrl(config))
                .header("Authorization", "Bearer ${config.phoneSecret}")
                .post(body.json.toRequestBody(JSON))
                .build()
            val call = RelayTls.client(http, config.certPin()).newCall(request)
            call.timeout().timeout(10, TimeUnit.SECONDS)
            val status = call.execute().use { it.code }
            if (status == 204) problems.markUploaded(body.upTo)
            else uploadFailed()
        } catch (_: Exception) {
            uploadFailed()
        }
    }

    private fun uploadFailed() = problems.record("warn", "diag.upload_failed", "daily diagnostics upload failed")

    private fun diagUrl(config: RelayConfig) = "${config.endpoint()}/v1/rooms/${config.room}/diag?role=phone"

    private companion object {
        const val DAY_MS = 24L * 60 * 60 * 1000
        val JSON = "application/json; charset=utf-8".toMediaType()
    }
}
