package app.tether.relay

import android.content.Context
import android.content.SharedPreferences

/** Structured result of the most recent relay push, kept locale-neutral until it reaches the screen. */
data class RelayPushResult(
    val timestampMs: Long,
    val sent: Boolean,
    val status: Int,
    val reason: String?,
)

/** Storage seam used by the relay client without making its unit tests depend on Android preferences. */
interface RelayPrefs {
    var config: RelayConfig?
    var barkDevice: String?
    var barkKey: String?
    var lastPush: RelayPushResult?
    fun clear()
}

/** Persists relay room credentials and Bark settings in the app-private `relay` preferences. */
class RelayStore(context: Context) : RelayPrefs {
    private val prefs: SharedPreferences = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /**
     * The room configuration every connection uses: the saved room, pointed at the built-in test relay while
     * [useTestRelay] is on. Writes always store the room as created.
     */
    override var config: RelayConfig?
        get() = savedConfig?.let {
            if (useTestRelay && RelayConfig.TEST_RELAY_URL.isNotEmpty()) it.copy(baseUrl = RelayConfig.TEST_RELAY_URL) else it
        }
        set(value) {
            prefs.edit().apply {
                if (value == null) {
                    remove(BASE_URL)
                    remove(ROOM)
                    remove(PHONE_SECRET)
                    remove(CLIENT_SECRET)
                } else {
                    putString(BASE_URL, value.baseUrl)
                    putString(ROOM, value.room)
                    putString(PHONE_SECRET, value.phoneSecret)
                    putString(CLIENT_SECRET, value.clientSecret)
                }
            }.apply()
        }

    /** The room exactly as created (its own relay URL), or null unless every required field is present. */
    val savedConfig: RelayConfig?
        get() {
            val baseUrl = prefs.getString(BASE_URL, null) ?: return null
            val room = prefs.getString(ROOM, null) ?: return null
            val phoneSecret = prefs.getString(PHONE_SECRET, null) ?: return null
            val clientSecret = prefs.getString(CLIENT_SECRET, null) ?: return null
            return RelayConfig(baseUrl, room, phoneSecret, clientSecret)
        }

    /** Routes the same room through the built-in test relay instead of its own relay URL. */
    var useTestRelay: Boolean
        get() = prefs.getBoolean(USE_TEST_RELAY, false)
        set(value) = prefs.edit().putBoolean(USE_TEST_RELAY, value).apply()

    /** With [useTestRelay] on, sends call audio only through the test relay's TURN server instead of a direct path. */
    var forceTestRelayTurn: Boolean
        get() = prefs.getBoolean(FORCE_TEST_RELAY_TURN, false)
        set(value) = prefs.edit().putBoolean(FORCE_TEST_RELAY_TURN, value).apply()

    /** True when WebRTC call audio must use TURN only: the test relay and its TURN override are both on. */
    val turnOnlyAudio: Boolean get() = useTestRelay && forceTestRelayTurn && RelayConfig.TEST_RELAY_URL.isNotEmpty()

    /** Bark device identifier used to route push requests, or null when unset. */
    override var barkDevice: String?
        get() = prefs.getString(BARK_DEVICE, null)
        set(value) = setString(BARK_DEVICE, value)

    /** Bark AES encryption key, or null when unset. */
    override var barkKey: String?
        get() = prefs.getString(BARK_KEY, null)
        set(value) = setString(BARK_KEY, value)

    /** Structured result of the most recent push, or null when no result has been recorded. */
    override var lastPush: RelayPushResult?
        get() {
            if (!prefs.contains(LAST_PUSH_AT)) return null
            return RelayPushResult(
                timestampMs = prefs.getLong(LAST_PUSH_AT, 0L),
                sent = prefs.getBoolean(LAST_PUSH_SENT, false),
                status = prefs.getInt(LAST_PUSH_STATUS, 0),
                reason = prefs.getString(LAST_PUSH_REASON, null),
            )
        }
        set(value) {
            prefs.edit().apply {
                remove(LAST_PUSH)
                if (value == null) {
                    remove(LAST_PUSH_AT)
                    remove(LAST_PUSH_SENT)
                    remove(LAST_PUSH_STATUS)
                    remove(LAST_PUSH_REASON)
                } else {
                    putLong(LAST_PUSH_AT, value.timestampMs)
                    putBoolean(LAST_PUSH_SENT, value.sent)
                    putInt(LAST_PUSH_STATUS, value.status)
                    if (value.reason == null) remove(LAST_PUSH_REASON) else putString(LAST_PUSH_REASON, value.reason)
                }
            }.apply()
        }

    /** Removes the relay configuration and every Bark setting from this preference file. */
    override fun clear() {
        prefs.edit().clear().apply()
    }

    private fun setString(key: String, value: String?) {
        prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    }

    private companion object {
        const val PREFS = "relay"
        const val BASE_URL = "base_url"
        const val ROOM = "room"
        const val PHONE_SECRET = "phone_secret"
        const val CLIENT_SECRET = "client_secret"
        const val BARK_DEVICE = "bark_device"
        const val BARK_KEY = "bark_key"
        const val LAST_PUSH = "last_push"
        const val LAST_PUSH_AT = "last_push_at"
        const val LAST_PUSH_SENT = "last_push_sent"
        const val LAST_PUSH_STATUS = "last_push_status"
        const val LAST_PUSH_REASON = "last_push_reason"
        const val USE_TEST_RELAY = "use_test_relay"
        const val FORCE_TEST_RELAY_TURN = "force_test_relay_turn"
    }
}
