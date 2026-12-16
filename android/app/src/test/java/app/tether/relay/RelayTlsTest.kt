package app.tether.relay

import java.io.IOException
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.Date
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.jce.provider.BouncyCastleProvider
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.fail
import org.junit.Test

class RelayTlsTest {
    @Test fun clientsAreCachedPerBaseAndPin() {
        val base = OkHttpClient()
        val otherBase = OkHttpClient()
        val pin = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32))

        assertSame(base, RelayTls.client(base, null))
        assertSame(RelayTls.client(base, pin), RelayTls.client(base, pin))
        assertNotSame(RelayTls.client(base, pin), RelayTls.client(otherBase, pin))
    }

    @Test fun trustManagerAcceptsOnlyThePinnedLeafCertificate() {
        val pinned = selfSignedCertificate()
        val other = selfSignedCertificate()
        val trustManager = RelayTls.trustManager(pin(pinned.certificate))

        assertEquals(0, trustManager.acceptedIssuers.size)
        trustManager.checkServerTrusted(arrayOf(pinned.certificate), "ECDSA")
        try {
            trustManager.checkServerTrusted(arrayOf(other.certificate), "ECDSA")
            fail("A certificate with a different DER hash must be rejected")
        } catch (_: CertificateException) {
            // Expected: the leaf certificate does not match the configured pin.
        }
    }

    @Test fun pinnedClientConnectsToMatchingSelfSignedServerAndRejectsAnotherPin() {
        val serverCertificate = selfSignedCertificate()
        val otherCertificate = selfSignedCertificate()
        val server = MockWebServer()
        server.useHttps(serverSslContext(serverCertificate).socketFactory, false)
        server.start()
        try {
            server.enqueue(MockResponse().setResponseCode(200).setBody("pinned"))
            val base = OkHttpClient.Builder()
                .callTimeout(5, TimeUnit.SECONDS)
                .build()
            val matchingClient = RelayTls.client(base, pin(serverCertificate.certificate))
            val request = Request.Builder().url(server.url("/pinned")).build()

            matchingClient.newCall(request).execute().use { response ->
                assertEquals(200, response.code)
                assertEquals("pinned", response.body?.string())
            }

            val mismatchedClient = RelayTls.client(base, pin(otherCertificate.certificate))
            try {
                mismatchedClient.newCall(request).execute().use { response ->
                    fail("A different pin must not connect; got HTTP ${response.code}")
                }
            } catch (_: IOException) {
                // Expected: the TLS handshake is rejected before an HTTP request is sent.
            }
        } finally {
            server.shutdown()
        }
    }

    private fun selfSignedCertificate(): CertificateIdentity {
        val keyPair = KeyPairGenerator.getInstance("EC").apply {
            initialize(256, SecureRandom())
        }.generateKeyPair()
        val name = X500Name("CN=relay.test")
        val now = System.currentTimeMillis()
        val certificateBuilder = JcaX509v3CertificateBuilder(
            name,
            BigInteger.valueOf(SERIAL.incrementAndGet()),
            Date(now - 60_000),
            Date(now + 86_400_000),
            name,
            keyPair.public,
        )
        val provider = BouncyCastleProvider()
        val signer = JcaContentSignerBuilder("SHA256withECDSA")
            .setProvider(provider)
            .build(keyPair.private)
        val certificate = JcaX509CertificateConverter()
            .setProvider(provider)
            .getCertificate(certificateBuilder.build(signer))
        return CertificateIdentity(keyPair, certificate)
    }

    private fun serverSslContext(identity: CertificateIdentity): SSLContext {
        val keyStore = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
            load(null, null)
            setKeyEntry("server", identity.keyPair.private, KEY_PASSWORD, arrayOf(identity.certificate))
        }
        val keyManagers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply {
            init(keyStore, KEY_PASSWORD)
        }.keyManagers
        return SSLContext.getInstance("TLS").apply {
            init(keyManagers, null, SecureRandom())
        }
    }

    private fun pin(certificate: X509Certificate): String = Base64.getUrlEncoder().withoutPadding()
        .encodeToString(MessageDigest.getInstance("SHA-256").digest(certificate.encoded))

    private data class CertificateIdentity(val keyPair: KeyPair, val certificate: X509Certificate)

    private companion object {
        val KEY_PASSWORD = "test-password".toCharArray()
        val SERIAL = java.util.concurrent.atomic.AtomicLong()
    }
}
