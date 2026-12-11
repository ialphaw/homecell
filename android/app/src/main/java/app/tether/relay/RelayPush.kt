package app.tether.relay

import org.json.JSONObject

/** Builds Bark notification payloads and their relay wire frames. */
object RelayPush {
    /** Creates the Bark call-ring JSON, optionally including the SIM label in its body. */
    fun ring(cid: String, who: String, simLabel: String?): String = JSONObject()
        .put("title", who)
        .put("body", if (simLabel == null) "Incoming call" else "Incoming call · $simLabel")
        .put("call", "1")
        .put("level", "timeSensitive")
        .put("sound", "minuet")
        .put("url", OPEN_URL)
        .put("group", "calls")
        .put("id", "call-$cid")
        .put("isArchive", "0")
        .toString()

    /** Creates the Bark deletion payload for a finished call notification. */
    fun clear(cid: String): String = JSONObject()
        .put("id", "call-$cid")
        .put("delete", "1")
        .toString()

    /** Creates a Bark SMS notification with a truncated body and an optional detected one-time code. */
    fun sms(who: String, text: String): String = JSONObject()
        .put("title", who)
        .put("body", text.take(SMS_BODY_LIMIT))
        .put("group", "sms")
        .put("url", OPEN_URL)
        .put("level", "timeSensitive")
        .apply { oneTimeCode(text)?.let { put("copy", it) } }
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

    /** Creates a relay push frame, setting `force` only when explicitly requested. */
    fun frame(id: String, device: String, sealed: BarkCrypto.Sealed, force: Boolean): String = JSONObject()
        .put("t", "push")
        .put("id", id)
        .put("device", device)
        .put("ct", sealed.ct)
        .put("iv", sealed.iv)
        .apply { if (force) put("force", true) }
        .toString()

    private const val OPEN_URL = "tether://open"
    private const val SMS_BODY_LIMIT = 120
    private val OTP_PATTERN = Regex(
        "(?<![0-9\\u06F0-\\u06F9\\u0660-\\u0669])[0-9\\u06F0-\\u06F9\\u0660-\\u0669]{4,8}(?![0-9\\u06F0-\\u06F9\\u0660-\\u0669])",
    )
}
