package app.tether.relay

import android.content.Context
import android.content.SharedPreferences

/** Storage seam used by the relay client without making its unit tests depend on Android preferences. */
interface RelayPrefs {
    var config: RelayConfig?
    var barkDevice: String?
    var barkKey: String?
    var lastPush: String?
    fun clear()
}

/** Persists relay room credentials and Bark settings in the app-private `relay` preferences. */
class RelayStore(context: Context) : RelayPrefs {
    private val prefs: SharedPreferences = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** The saved room configuration, or null unless every required field is present. */
    override var config: RelayConfig?
        get() {
            val baseUrl = prefs.getString(BASE_URL, null) ?: return null
            val room = prefs.getString(ROOM, null) ?: return null
            val phoneSecret = prefs.getString(PHONE_SECRET, null) ?: return null
            val clientSecret = prefs.getString(CLIENT_SECRET, null) ?: return null
            return RelayConfig(baseUrl, room, phoneSecret, clientSecret)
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

    /** Bark device identifier used to route push requests, or null when unset. */
    override var barkDevice: String?
        get() = prefs.getString(BARK_DEVICE, null)
        set(value) = setString(BARK_DEVICE, value)

    /** Bark AES encryption key, or null when unset. */
    override var barkKey: String?
        get() = prefs.getString(BARK_KEY, null)
        set(value) = setString(BARK_KEY, value)

    /** Human-readable result of the most recent push, or null when no result has been recorded. */
    override var lastPush: String?
        get() = prefs.getString(LAST_PUSH, null)
        set(value) = setString(LAST_PUSH, value)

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
    }
}
