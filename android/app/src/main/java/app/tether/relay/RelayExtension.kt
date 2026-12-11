package app.tether.relay

import android.os.Build
import android.os.Handler
import android.os.Looper
import app.tether.core.Message
import app.tether.core.ext.ExtensionHost
import app.tether.core.ext.ExtensionSession
import app.tether.core.ext.TetherExtension
import java.util.concurrent.atomic.AtomicBoolean
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject

/** Receives Bark credentials from the linked client and lets it request a test push. */
class RelayExtension internal constructor(
    private val store: RelayPrefs,
    private val push: (json: String, force: Boolean, onResult: ((sent: Boolean, status: Int) -> Unit)?) -> Boolean,
    private val deviceName: () -> String,
    private val testPushBody: (deviceName: String) -> String,
    private val schedule: (delayMs: Long, block: () -> Unit) -> Unit,
    private val onBarkConfigured: () -> Unit,
) : TetherExtension {
    constructor(
        store: RelayPrefs,
        relay: RelayClient,
        deviceName: () -> String = { Build.MODEL },
        testPushBody: (deviceName: String) -> String = { "Test push from $it" },
    ) : this(
        store,
        { json, force, onResult -> relay.push(json, force, onResult) },
        deviceName,
        testPushBody,
        { delayMs, block -> Handler(Looper.getMainLooper()).postDelayed({ block() }, delayMs) },
        relay::notifyChanged,
    )

    override val id = ID
    override val types = setOf(BARK, TEST)

    override fun onMessage(session: ExtensionSession, message: Message) {
        if (message.id == null) return
        when (message.t) {
            BARK -> configureBark(session, message)
            TEST -> testPush(session, message)
        }
    }

    private fun configureBark(session: ExtensionSession, message: Message) {
        val device = message.b.opt("device") as? String
        if (device == null || !DEVICE.matches(device)) {
            session.reply(message, JSONObject().put("ok", false).put("error", "bad_device"))
            return
        }
        val key = message.b.opt("key") as? String
        if (key == null || !KEY.matches(key)) {
            session.reply(message, JSONObject().put("ok", false).put("error", "bad_key"))
            return
        }
        if (!session.dry) {
            store.barkDevice = device
            store.barkKey = key
            onBarkConfigured()
        }
        session.reply(message, JSONObject().put("ok", true))
    }

    private fun testPush(session: ExtensionSession, message: Message) {
        if (session.dry) {
            session.reply(message, JSONObject().put("sent", false).put("status", 0).put("error", "dry"))
            return
        }
        val replied = AtomicBoolean(false)
        fun reply(body: JSONObject) {
            if (replied.compareAndSet(false, true)) session.reply(message, body)
        }

        val accepted = push(
            RelayPush.sms("Tether", testPushBody(deviceName())),
            true,
        ) { sent, status -> reply(JSONObject().put("sent", sent).put("status", status)) }
        if (!accepted) {
            reply(JSONObject().put("sent", false).put("status", 0).put("error", "not_configured"))
            return
        }
        schedule(PUSH_TIMEOUT_MS) {
            reply(JSONObject().put("sent", false).put("status", 0).put("error", "timeout"))
        }
    }

    companion object {
        const val ID = "x.online.ialphaw.relay"
        const val BARK = "$ID.bark"
        const val TEST = "$ID.test"
        const val PUSH_TIMEOUT_MS = 10_000L
        private val DEVICE = Regex("^[A-Za-z0-9_-]{1,64}$")
        private val KEY = Regex("^[A-Za-z0-9]{32}$")
    }
}

/** Creates a relay room and returns its local-only credentials after the relay accepts the enrollment. */
object RelayRooms {
    sealed class Failure(message: String) : IllegalStateException(message)
    class InvalidUrl : Failure("invalid_url")
    data class HttpFailure(val status: Int) : Failure("http_failure")
    class NetworkFailure : Failure("network_failure")

    private val JSON = "application/json; charset=utf-8".toMediaType()
    private val LOCAL_HTTP_HOSTS = setOf("127.0.0.1", "localhost", "10.0.2.2")

    /** Accepts a bare relay origin, trims whitespace/trailing slashes, and restricts plain HTTP to local hosts. */
    fun normalizeBaseUrl(input: String): String? {
        val normalized = input.trim().trimEnd('/')
        if (!normalized.startsWith("https://") && !normalized.startsWith("http://")) return null
        val parsed = normalized.toHttpUrlOrNull() ?: return null
        if (parsed.username.isNotEmpty() || parsed.password.isNotEmpty()) return null
        if (parsed.encodedPath != "/" || parsed.query != null || parsed.fragment != null) return null
        return when {
            normalized.startsWith("https://") && parsed.isHttps -> normalized
            normalized.startsWith("http://") && !parsed.isHttps && parsed.host in LOCAL_HTTP_HOSTS -> normalized
            else -> null
        }
    }

    /** Enrolls a newly generated room. The enrollment token is only sent as a request header and is never retained. */
    fun create(http: OkHttpClient, baseUrl: String, enrollToken: String): Result<RelayConfig> {
        val normalized = normalizeBaseUrl(baseUrl)
            ?: return Result.failure(InvalidUrl())
        val config = RelayConfig.generate(normalized)
        return try {
            val body = JSONObject()
                .put("room", config.room)
                .put("phoneHash", RelayConfig.sha256Hex(config.phoneSecret))
                .put("clientHash", RelayConfig.sha256Hex(config.clientSecret))
                .toString()
                .toRequestBody(JSON)
            val request = Request.Builder()
                .url(config.roomsUrl())
                .header("Authorization", "Bearer $enrollToken")
                .post(body)
                .build()
            http.newCall(request).execute().use { response ->
                if (response.code == 201) Result.success(config)
                else Result.failure(HttpFailure(response.code))
            }
        } catch (_: Exception) {
            // Do not surface transport exceptions: their messages may include request details.
            Result.failure(NetworkFailure())
        }
    }
}
