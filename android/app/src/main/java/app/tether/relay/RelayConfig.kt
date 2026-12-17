package app.tether.relay

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/** Room identity and credentials used by the Android phone's relay connection. */
data class RelayConfig(
    /** HTTP(S) base URL of the relay. */
    val baseUrl: String,
    /** 22-character base64url room identifier. */
    val room: String,
    /** 43-character base64url secret used to authenticate the phone socket. */
    val phoneSecret: String,
    /** 43-character base64url secret used to authenticate and pair the client. */
    val clientSecret: String,
) {
    /** Returns the request origin without its pairing-only certificate pin fragment. */
    fun endpoint(): String = baseUrl.substringBefore('#').trimEnd('/')

    /** Returns the 43-character base64url SHA-256 pin, or null when no valid pin is present. */
    fun certPin(): String? {
        val separator = baseUrl.indexOf('#')
        if (separator < 0) return null
        return CERT_PIN_PATTERN.matchEntire(baseUrl.substring(separator + 1))?.groupValues?.get(1)
    }

    /** Derives the phone WebSocket URL, using `ws` for an `http` base URL and `wss` otherwise. */
    fun wsUrl(): String {
        val base = endpoint()
        val socketBase = when {
            base.startsWith("https://") -> "wss://${base.removePrefix("https://")}"
            base.startsWith("http://") -> "ws://${base.removePrefix("http://")}"
            else -> base
        }
        return "$socketBase/v1/rooms/$room/ws?role=phone"
    }

    /** Returns the room-creation endpoint with any trailing slash removed from [baseUrl]. */
    fun roomsUrl(): String = "${endpoint()}/v1/rooms"

    /** Encodes the normalized base URL, room, and client secret as unpadded base64url UTF-8. */
    fun pairParam(): String = Base64.getUrlEncoder().withoutPadding()
        .encodeToString("${normalizedBaseUrlForPairing()}|$room|$clientSecret".toByteArray(Charsets.UTF_8))

    override fun toString(): String =
        "RelayConfig(baseUrl=$baseUrl, room=$room, phoneSecret=***, clientSecret=***)"

    private fun normalizedBaseUrlForPairing(): String {
        val separator = baseUrl.indexOf('#')
        val base = (if (separator < 0) baseUrl else baseUrl.substring(0, separator)).trimEnd('/')
        return if (separator < 0) base else base + baseUrl.substring(separator)
    }

    companion object {
        private val CERT_PIN_PATTERN = Regex("""sha256=([A-Za-z0-9_-]{43})""")
        /** Default relay endpoint. */
        const val DEFAULT_URL = "https://bridge.ialphaw.online"

        /**
         * The owner's self-hosted relay (reached by IP, its certificate pinned) behind the "Iran relay (test)" switch,
         * from `homecell.testRelayUrl` in local.properties; empty when not set, and the switch is then not offered.
         */
        val TEST_RELAY_URL: String = app.tether.BuildConfig.TEST_RELAY_URL

        /** Creates a room id and independent phone and client secrets from secure random bytes. */
        fun generate(baseUrl: String, random: SecureRandom = SecureRandom()): RelayConfig {
            fun token(byteCount: Int): String = Base64.getUrlEncoder().withoutPadding()
                .encodeToString(ByteArray(byteCount).also { random.nextBytes(it) })

            return RelayConfig(baseUrl, token(16), token(32), token(32))
        }

        /** Returns lowercase hexadecimal SHA-256 of the UTF-8 text. */
        fun sha256Hex(s: String): String {
            val hex = "0123456789abcdef"
            return MessageDigest.getInstance("SHA-256").digest(s.toByteArray(Charsets.UTF_8)).joinToString("") { byte ->
                val value = byte.toInt() and 0xff
                "${hex[value ushr 4]}${hex[value and 0x0f]}"
            }
        }
    }
}
