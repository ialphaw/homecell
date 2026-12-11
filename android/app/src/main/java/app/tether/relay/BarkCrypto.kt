package app.tether.relay

import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/** AES-CBC sealing and key material generation for Bark push payloads. */
object BarkCrypto {
    /** Encrypted payload and its ASCII initialization vector. */
    data class Sealed(
        /** Standard base64 ciphertext. */
        val ct: String,
        /** ASCII initialization vector used to encrypt this payload. */
        val iv: String,
    )

    /** Encrypts UTF-8 JSON with AES-256-CBC; [key] must be 32 ASCII characters and [iv] 16. */
    fun seal(json: String, key: String, iv: String = randomIv()): Sealed {
        require(key.length == KEY_LENGTH && key.all { it.code <= 0x7f }) { "Bark AES key must be 32 ASCII characters" }
        require(iv.length == IV_LENGTH && iv.all { it.code <= 0x7f }) { "Bark AES IV must be 16 ASCII characters" }

        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(key.toByteArray(Charsets.US_ASCII), "AES"),
            IvParameterSpec(iv.toByteArray(Charsets.US_ASCII)),
        )
        val encrypted = cipher.doFinal(json.toByteArray(Charsets.UTF_8))
        return Sealed(Base64.getEncoder().encodeToString(encrypted), iv)
    }

    /** Generates a random 16-character alphanumeric ASCII initialization vector. */
    fun randomIv(random: SecureRandom = SecureRandom()): String = randomText(IV_LENGTH, random)

    /** Generates a random 32-character alphanumeric ASCII AES key. */
    fun newKey(random: SecureRandom = SecureRandom()): String = randomText(KEY_LENGTH, random)

    private fun randomText(length: Int, random: SecureRandom): String = buildString(length) {
        repeat(length) { append(ALPHANUMERIC[random.nextInt(ALPHANUMERIC.length)]) }
    }

    private const val KEY_LENGTH = 32
    private const val IV_LENGTH = 16
    private const val ALPHANUMERIC = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
}
