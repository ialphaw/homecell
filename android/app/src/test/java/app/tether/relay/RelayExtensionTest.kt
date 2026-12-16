package app.tether.relay

import app.tether.core.Message
import app.tether.core.ext.ExtensionLink
import app.tether.core.ext.ExtensionRegistry
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayExtensionTest {
    @Test fun validBarkConfigIsStoredAndAcknowledged() {
        val store = FakePrefs()
        var notified = 0
        val harness = Harness(extension(store, onBarkConfigured = { notified++ }))

        harness.deliver(BARK, JSONObject().put("device", "AbCd_1234").put("key", "k".repeat(32)))
        val reply = harness.reply()

        assertEquals(41, reply.re)
        assertTrue(reply.b.getBoolean("ok"))
        assertEquals("AbCd_1234", store.barkDevice)
        assertEquals("k".repeat(32), store.barkKey)
        assertEquals(1, notified)
    }

    @Test fun dryBarkConfigAcknowledgesWithoutStoringOrNotifying() {
        val store = FakePrefs()
        var notified = 0
        val harness = Harness(extension(store, onBarkConfigured = { notified++ }))
        harness.link.dry = true

        harness.deliver(BARK, JSONObject().put("device", "AbCd_1234").put("key", "k".repeat(32)))
        val reply = harness.reply()

        assertTrue(reply.b.getBoolean("ok"))
        assertNull(store.barkDevice)
        assertNull(store.barkKey)
        assertEquals(0, notified)
    }

    @Test fun dryTestPushRepliesWithoutCallingPushOrSchedulingTimeout() {
        var pushCalled = false
        val scheduled = ArrayList<() -> Unit>()
        val harness = Harness(extension(
            FakePrefs(),
            push = { _, _, _ -> pushCalled = true; true },
            schedule = { _, run -> scheduled += run },
        ))
        harness.link.dry = true

        val reply = harness.request(TEST, JSONObject())

        assertFalse(pushCalled)
        assertTrue(scheduled.isEmpty())
        assertFalse(reply.b.getBoolean("sent"))
        assertEquals(0, reply.b.getInt("status"))
        assertEquals("dry", reply.b.getString("error"))
    }

    @Test fun malformedBarkKeyIsRejectedWithoutStoringEitherCredential() {
        val store = FakePrefs()
        val harness = Harness(extension(store))

        harness.deliver(BARK, JSONObject().put("device", "device_1").put("key", "k".repeat(31)))
        val reply = harness.reply()

        assertEquals(false, reply.b.getBoolean("ok"))
        assertEquals("bad_key", reply.b.getString("error"))
        assertNull(store.barkDevice)
        assertNull(store.barkKey)
    }

    @Test fun malformedBarkDeviceIsRejectedWithoutStoringEitherCredential() {
        val store = FakePrefs()
        val harness = Harness(extension(store))

        harness.deliver(BARK, JSONObject().put("device", "bad/device").put("key", "k".repeat(32)))
        val reply = harness.reply()

        assertEquals(false, reply.b.getBoolean("ok"))
        assertEquals("bad_device", reply.b.getString("error"))
        assertNull(store.barkDevice)
        assertNull(store.barkKey)
    }

    @Test fun testPushWithoutRelayOrBarkConfigIsNotConfigured() {
        val store = FakePrefs()
        var pushCalled = false
        val scheduled = ArrayList<() -> Unit>()
        val harness = Harness(extension(store, push = { _, _, _ -> pushCalled = true; false }, schedule = { _, run -> scheduled += run }))

        val reply = harness.request(TEST, JSONObject())

        assertTrue(pushCalled)
        assertEquals(false, reply.b.getBoolean("sent"))
        assertEquals(0, reply.b.getInt("status"))
        assertEquals("not_configured", reply.b.getString("error"))
        assertTrue(scheduled.isEmpty())
        assertEquals(1, harness.link.sent.size)
    }

    @Test fun testPushWaitsForRelayResultAndRepliesOnlyOnce() {
        val store = FakePrefs()
        var pushedJson: String? = null
        var pushedForce: Boolean? = null
        var result: ((Boolean, Int) -> Unit)? = null
        val scheduled = ArrayList<Pair<Long, () -> Unit>>()
        val harness = Harness(extension(store, push = { json, force, onResult ->
            pushedJson = json; pushedForce = force; result = onResult; true
        }, deviceName = { "Galaxy A52" }, schedule = { delay, run -> scheduled += delay to run }))

        harness.deliver(TEST, JSONObject())

        assertEquals(10_000L, scheduled.single().first)
        val payload = JSONObject(requireNotNull(pushedJson))
        assertEquals("Cellular", payload.getString("title"))
        assertEquals("Test push from Galaxy A52", payload.getString("body"))
        assertEquals("sms", payload.getString("group"))
        assertEquals("tether://messages", payload.getString("url"))
        assertEquals("timeSensitive", payload.getString("level"))
        assertEquals(true, pushedForce)
        assertTrue(harness.link.sent.isEmpty())
        result!!(true, 201)
        scheduled.single().second.invoke()
        result!!(false, 0)

        assertEquals(1, harness.link.sent.size)
        assertTrue(harness.link.sent.single().b.getBoolean("sent"))
        assertEquals(201, harness.link.sent.single().b.getInt("status"))
        assertFalse(harness.link.sent.single().b.has("error"))
    }

    @Test fun acceptedTestPushTimesOutOnceIfRelayNeverReplies() {
        val scheduled = ArrayList<() -> Unit>()
        var result: ((Boolean, Int) -> Unit)? = null
        val harness = Harness(extension(FakePrefs(), push = { _, _, onResult -> result = onResult; true }, schedule = { _, run -> scheduled += run }))

        harness.deliver(TEST, JSONObject())
        scheduled.single().invoke()
        result!!(true, 200)

        assertEquals(1, harness.link.sent.size)
        assertFalse(harness.link.sent.single().b.getBoolean("sent"))
        assertEquals(0, harness.link.sent.single().b.getInt("status"))
        assertEquals("timeout", harness.link.sent.single().b.getString("error"))
    }

    @Test fun testPushUsesLocalizedBodyBuilder() {
        var json: String? = null
        val harness = Harness(extension(
            FakePrefs(),
            push = { payload, _, _ -> json = payload; false },
            deviceName = { "Galaxy A52" },
            testPushBody = { "آزمایش اعلان از $it" },
        ))

        harness.request(TEST, JSONObject())

        assertEquals("آزمایش اعلان از Galaxy A52", JSONObject(requireNotNull(json)).getString("body"))
    }

    @Test fun relayUrlIsNormalizedAndHttpIsRestrictedToLocalHosts() {
        assertEquals("https://relay.example", RelayRooms.normalizeBaseUrl("  https://relay.example///  "))
        assertEquals("http://127.0.0.1:8787", RelayRooms.normalizeBaseUrl("http://127.0.0.1:8787/"))
        assertEquals("http://localhost:8787", RelayRooms.normalizeBaseUrl("http://localhost:8787"))
        assertEquals("http://10.0.2.2:8787", RelayRooms.normalizeBaseUrl("http://10.0.2.2:8787"))
        assertNull(RelayRooms.normalizeBaseUrl("http://relay.example"))
        assertNull(RelayRooms.normalizeBaseUrl("ftp://relay.example"))
        assertNull(RelayRooms.normalizeBaseUrl("https://"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example/path"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example?query=1"))
        val pin = "A".repeat(43)
        assertEquals("https://relay.example#sha256=$pin", RelayRooms.normalizeBaseUrl("https://relay.example///#sha256=$pin"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example#fragment"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example#sha256=${"A".repeat(42)}"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example#sha256=${"A".repeat(42)}!"))
        assertNull(RelayRooms.normalizeBaseUrl("https://relay.example#sha256=${"A".repeat(43)}#extra"))
        assertNull(RelayRooms.normalizeBaseUrl("http://127.0.0.1:8787#sha256=$pin"))
    }

    @Test fun roomCreationSendsRoomAndHashesWithEnrollmentBearer() = withServer { server ->
        server.enqueue(MockResponse().setResponseCode(201))
        val http = OkHttpClient()

        val result = RelayRooms.create(http, server.url("/").toString(), "enroll-secret")
        val config = result.getOrThrow()
        val request = requireNotNull(server.takeRequest(5, TimeUnit.SECONDS))
        val body = JSONObject(request.body.readUtf8())

        assertEquals("POST", request.method)
        assertEquals("/v1/rooms", request.path)
        assertEquals("Bearer enroll-secret", request.getHeader("Authorization"))
        assertEquals(config.room, body.getString("room"))
        assertEquals(sha256(config.phoneSecret), body.getString("phoneHash"))
        assertEquals(sha256(config.clientSecret), body.getString("clientHash"))
    }

    @Test fun invalidRoomUrlReturnsTypedFailure() {
        val result = RelayRooms.create(OkHttpClient(), "https://relay.example/path", "enroll-secret")

        assertTrue(result.exceptionOrNull() is RelayRooms.InvalidUrl)
    }

    @Test fun roomCreationReportsTypedHttpStatusWithoutLeakingEnrollmentToken() = withServer { server ->
        server.enqueue(MockResponse().setResponseCode(401).setBody("enroll-secret rejected"))
        val result = RelayRooms.create(OkHttpClient(), server.url("/").toString(), "enroll-secret")
        val failure = result.exceptionOrNull()

        assertTrue(failure is RelayRooms.HttpFailure)
        assertEquals(401, (failure as RelayRooms.HttpFailure).status)
        assertFalse(failure.message.orEmpty().contains("enroll-secret"))
        assertEquals("Bearer enroll-secret", requireNotNull(server.takeRequest(5, TimeUnit.SECONDS)).getHeader("Authorization"))
    }

    @Test fun roomCreationReportsTypedNetworkFailureWithoutLeakingEnrollmentToken() = withServer { server ->
        server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AT_START))
        val http = OkHttpClient.Builder().retryOnConnectionFailure(false).build()
        val result = RelayRooms.create(http, server.url("/").toString(), "enroll-secret")
        val failure = result.exceptionOrNull()

        assertTrue(failure is RelayRooms.NetworkFailure)
        assertFalse(failure?.message.orEmpty().contains("enroll-secret"))
    }

    @Test fun malformedEnrollmentTokenCannotEscapeInAnExceptionMessage() = withServer { server ->
        val token = "enroll-secret" + 10.toChar() + "X-Test: injected"

        val result = RelayRooms.create(OkHttpClient(), server.url("/").toString(), token)

        assertTrue(result.isFailure)
        assertFalse(result.exceptionOrNull()?.message.orEmpty().contains("enroll-secret"))
    }

    private fun extension(
        store: RelayPrefs,
        push: (String, Boolean, ((Boolean, Int) -> Unit)?) -> Boolean = { _, _, _ -> false },
        deviceName: () -> String = { "Test Phone" },
        testPushBody: (String) -> String = { "Test push from $it" },
        schedule: (Long, () -> Unit) -> Unit = { _, _ -> },
        onBarkConfigured: () -> Unit = {},
    ) = RelayExtension(store, push, deviceName, testPushBody, schedule, onBarkConfigured)

    private fun withServer(block: (MockWebServer) -> Unit) {
        val server = MockWebServer()
        server.start()
        try { block(server) } finally { server.shutdown() }
    }

    private fun sha256(value: String): String {
        val hex = "0123456789abcdef"
        return MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8)).joinToString("") { byte ->
            val b = byte.toInt() and 0xff
            "${hex[b ushr 4]}${hex[b and 0x0f]}"
        }
    }

    private class FakePrefs : RelayPrefs {
        override var config: RelayConfig? = null
        override var barkDevice: String? = null
        override var barkKey: String? = null
        override var lastPush: RelayPushResult? = null
        override fun clear() { config = null; barkDevice = null; barkKey = null; lastPush = null }
    }

    private class Harness(extension: RelayExtension) {
        val link = MemoryLink()
        private val registry = ExtensionRegistry().apply { register(extension); start(); linkUp(link) }
        fun deliver(type: String, body: JSONObject) {
            assertTrue(registry.route(link, Message(type, body, id = 41)))
        }
        fun request(type: String, body: JSONObject): Message {
            deliver(type, body)
            return reply()
        }
        fun reply(): Message = requireNotNull(link.sent.singleOrNull())
    }

    private class MemoryLink : ExtensionLink {
        override val peerName = "Test iPhone"
        override val peerKind = "iphone"
        override val transport = "memory"
        override var dry = false
        val sent = ArrayList<Message>()
        override fun send(m: Message): Boolean { sent += m; return true }
    }

    private companion object {
        const val BARK = "x.online.ialphaw.relay.bark"
        const val TEST = "x.online.ialphaw.relay.test"
    }
}
