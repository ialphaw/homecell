package app.tether.relay

import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.WeakHashMap
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager
import okhttp3.OkHttpClient

/** Builds and caches relay clients that trust only the configured leaf-certificate pin. */
object RelayTls {
    private val clientsByBase = WeakHashMap<OkHttpClient, MutableMap<String, OkHttpClient>>()
    private val PIN_PATTERN = Regex("[A-Za-z0-9_-]{43}")

    /** Returns the shared client when unpinned, or a cached pin-bound copy of [base]. */
    fun client(base: OkHttpClient, pin: String?): OkHttpClient {
        if (pin == null) return base
        return synchronized(clientsByBase) {
            clientsByBase.getOrPut(base) { HashMap() }.getOrPut(pin) {
                val trustManager = trustManager(pin)
                val context = SSLContext.getInstance("TLS").apply {
                    init(null, arrayOf(trustManager), SecureRandom())
                }
                base.newBuilder()
                    .sslSocketFactory(context.socketFactory, trustManager)
                    .hostnameVerifier { _, _ -> true }
                    .build()
            }
        }
    }

    /** Pin-only trust manager, exposed internally so its exact leaf-check can be tested directly. */
    internal fun trustManager(pin: String): X509TrustManager {
        require(PIN_PATTERN.matches(pin)) { "Invalid SHA-256 certificate pin" }
        val expectedPin = Base64.getUrlDecoder().decode(pin)
        require(
            expectedPin.size == 32 && Base64.getUrlEncoder().withoutPadding().encodeToString(expectedPin) == pin,
        ) { "Invalid SHA-256 certificate pin" }

        return object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) {
                throw CertificateException("Client certificates are not trusted")
            }

            override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) {
                val leaf = chain.firstOrNull() ?: throw CertificateException("Empty certificate chain")
                val actualPin = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
                if (!MessageDigest.isEqual(expectedPin, actualPin)) {
                    throw CertificateException("Certificate pin mismatch")
                }
            }

            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
    }
}
