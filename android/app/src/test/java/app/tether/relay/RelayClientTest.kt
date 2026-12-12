package app.tether.relay

import app.tether.link.Transport
import java.io.IOException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import okhttp3.OkHttpClient
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayClientTest {
    @Test fun usesCappedExponentialBackoff() {
        assertEquals(1_000L, RelayClient.backoffMs(0))
        assertEquals(2_000L, RelayClient.backoffMs(1))
        assertEquals(32_000L, RelayClient.backoffMs(5))
        assertEquals(60_000L, RelayClient.backoffMs(6))
        assertEquals(60_000L, RelayClient.backoffMs(20))
    }

    @Test fun authenticatesPhoneSocketAtRoomPath() = withFixture {
        val listener = ServerListener()
        val request = start(listener)

        assertEquals("/v1/rooms/${"r".repeat(22)}/ws?role=phone", request.path)
        assertEquals("Bearer phone-secret", request.getHeader("Authorization"))
    }
    @Test fun routesSignalFramesOnlyToTheSignalCallback() {
        val signals = LinkedBlockingQueue<JSONObject>()
        Fixture(onSignal = { signals.offer(it) }).use {
            val listener = ServerListener()
            it.start(listener)
            assertTrue(it.awaitConnected())
            listener.awaitSocket()

            listener.sendText("""{"t":"sig","k":"offer","id":"test_1","sdp":"offer","relayOnly":false}""")

            val signal = requireNotNull(signals.poll(5, TimeUnit.SECONDS))
            assertEquals("offer", signal.getString("k"))
            assertFalse(it.client.peerUp)
            assertTrue(it.transports.isEmpty())
        }
    }

    @Test fun signalSendReturnsFalseWhileDisconnected() = withFixture {
        assertFalse(client.sendSignal(JSONObject("""{"t":"sig","k":"bye","id":"test_1"}""")))
    }
    @Test fun sendsSignalFramesOverTheConnectedSocket() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()

        assertTrue(client.sendSignal(JSONObject("""{"t":"sig","k":"bye","id":"test_1"}""")))

        assertEquals("bye", JSONObject(requireNotNull(listener.textMessages.poll(5, TimeUnit.SECONDS))).getString("k"))
    }

    @Test fun forwardsPeerBytesInBothDirections() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()
        listener.sendText("""{"t":"peer","up":true}""")

        val transport = awaitTransport()
        assertTrue(transport is RelayTransport)
        assertEquals("relay", transport.label)
        assertEquals(1, transports.size)
        val inbound = LinkedBlockingQueue<ByteArray>()
        transport.start({ bytes, size -> inbound.offer(bytes.copyOf(size)) }, {})
        listener.sendBinary(byteArrayOf(1, 2, 3))
        assertArrayEquals(byteArrayOf(1, 2, 3), inbound.poll(5, TimeUnit.SECONDS))

        transport.write(byteArrayOf(9))
        assertArrayEquals(byteArrayOf(9), listener.binaryMessages.poll(5, TimeUnit.SECONDS))
    }

    @Test fun peerDownClosesTransportOnceAndRejectsWrites() = withFixture {
        val listener = ServerListener()
        start(listener)
        listener.awaitSocket()
        listener.sendText("""{"t":"peer","up":true}""")
        val transport = awaitTransport()
        val closed = AtomicInteger()
        val closedLatch = CountDownLatch(1)
        transport.start({ _, _ -> }, { closed.incrementAndGet(); closedLatch.countDown() })

        listener.sendText("""{"t":"peer","up":false}""")
        assertTrue(closedLatch.await(5, TimeUnit.SECONDS))
        assertEquals(1, closed.get())
        assertThrows(IOException::class.java) { transport.write(byteArrayOf(9)) }
    }

    @Test fun repeatedPeerUpClosesOldTransportAndRoutesOnlyToReplacement() = withFixture {
        val listener = ServerListener()
        start(listener)
        listener.awaitSocket()
        listener.sendText("""{"t":"peer","up":true}""")
        val oldTransport = awaitTransport()
        val oldBytes = LinkedBlockingQueue<ByteArray>()
        val oldClosed = AtomicInteger()
        oldTransport.start({ bytes, size -> oldBytes.offer(bytes.copyOf(size)) }, { oldClosed.incrementAndGet() })

        listener.sendBinary(byteArrayOf(1))
        assertArrayEquals(byteArrayOf(1), oldBytes.poll(5, TimeUnit.SECONDS))
        listener.sendText("""{"t":"peer","up":true}""")
        val newTransport = awaitTransport()
        assertEquals(1, oldClosed.get())

        val newBytes = LinkedBlockingQueue<ByteArray>()
        newTransport.start({ bytes, size -> newBytes.offer(bytes.copyOf(size)) }, {})
        listener.sendBinary(byteArrayOf(2, 3))
        assertArrayEquals(byteArrayOf(2, 3), newBytes.poll(5, TimeUnit.SECONDS))
        assertNull(oldBytes.poll(100, TimeUnit.MILLISECONDS))
        assertEquals(2, transports.size)
    }

    @Test fun pushSealsBarkPayloadAndResolvesResultFrame() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()
        store.barkDevice = "dev"
        store.barkKey = "k".repeat(32)
        val json = """{"title":"caller"}"""
        val results = LinkedBlockingQueue<Pair<Boolean, Int>>()

        assertTrue(client.push(json, nid = "call-7") { sent, status -> results.offer(sent to status) })
        val frame = JSONObject(requireNotNull(listener.textMessages.poll(5, TimeUnit.SECONDS)))
        val iv = frame.getString("iv")
        assertEquals("push", frame.getString("t"))
        assertEquals("dev", frame.getString("device"))
        assertEquals("call-7", frame.getString("nid"))
        val id = frame.getString("id")
        assertTrue(id.matches(Regex("^[A-Za-z0-9_-]{1,32}$")))
        assertEquals(16, iv.length)
        assertEquals(BarkCrypto.seal(json, store.barkKey!!, iv).ct, frame.getString("ct"))
        assertFalse(frame.has("force"))

        val startedAt = System.currentTimeMillis()
        listener.sendText("""{"t":"pushed","id":"$id","sent":true,"status":200}""")
        assertEquals(true to 200, results.poll(5, TimeUnit.SECONDS))
        val lastPush = requireNotNull(store.lastPush)
        assertTrue(lastPush.sent)
        assertEquals(200, lastPush.status)
        assertNull(lastPush.reason)
        assertTrue(lastPush.timestampMs in startedAt..System.currentTimeMillis())
    }

    @Test fun deletePushSendsOnlyThePlaintextBarkDeleteFields() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()
        store.barkDevice = "dev"

        assertTrue(client.pushDelete("call-7"))
        val frame = JSONObject(requireNotNull(listener.textMessages.poll(5, TimeUnit.SECONDS)))

        assertEquals(setOf("t", "id", "device", "nid", "delete", "force"), frame.keys().asSequence().toSet())
        assertEquals("push", frame.getString("t"))
        assertEquals("dev", frame.getString("device"))
        assertEquals("call-7", frame.getString("nid"))
        assertTrue(frame.getBoolean("delete"))
        assertTrue(frame.getBoolean("force"))
    }

    @Test fun pushResultsMatchIdsAndReasonSpecificStatus() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()
        store.barkDevice = "dev"
        store.barkKey = "k".repeat(32)
        val firstResult = LinkedBlockingQueue<Pair<Boolean, Int>>()
        val secondResult = LinkedBlockingQueue<Pair<Boolean, Int>>()

        assertTrue(client.push("first") { sent, status -> firstResult.offer(sent to status) })
        assertTrue(client.push("second") { sent, status -> secondResult.offer(sent to status) })
        val firstFrame = JSONObject(requireNotNull(listener.textMessages.poll(5, TimeUnit.SECONDS)))
        val secondFrame = JSONObject(requireNotNull(listener.textMessages.poll(5, TimeUnit.SECONDS)))
        val firstId = firstFrame.getString("id")
        val secondId = secondFrame.getString("id")
        assertNotEquals(firstId, secondId)

        listener.sendText("""{"t":"pushed","id":"$secondId","sent":false,"status":0,"reason":"foreground"}""")
        assertEquals(false to 0, secondResult.poll(5, TimeUnit.SECONDS))
        val foreground = requireNotNull(store.lastPush)
        assertFalse(foreground.sent)
        assertEquals(0, foreground.status)
        assertEquals("foreground", foreground.reason)

        listener.sendText("""{"t":"pushed","id":"$firstId","sent":false,"status":0,"reason":"network"}""")
        assertEquals(false to 0, firstResult.poll(5, TimeUnit.SECONDS))
        val network = requireNotNull(store.lastPush)
        assertFalse(network.sent)
        assertEquals(0, network.status)
        assertEquals("network", network.reason)
    }

    @Test fun localTransportCloseClosesSocketAndReconnectsImmediately() = withFixture {
        val first = ServerListener()
        start(first)
        first.awaitSocket()
        listenerPeerUp(first)
        val transport = awaitTransport()
        val inbound = LinkedBlockingQueue<ByteArray>()
        val closed = CountDownLatch(1)
        transport.start({ bytes, size -> inbound.offer(bytes.copyOf(size)) }, { closed.countDown() })
        first.sendBinary(byteArrayOf(1))
        assertArrayEquals(byteArrayOf(1), inbound.poll(5, TimeUnit.SECONDS))
        val second = ServerListener()
        enqueue(second)

        transport.close()

        assertTrue(closed.await(5, TimeUnit.SECONDS))
        assertEquals(1000, first.closingCodes.poll(5, TimeUnit.SECONDS))
        val reconnectTask = scheduler.await(0L)
        reconnectTask()
        requireNotNull(server.takeRequest(5, TimeUnit.SECONDS))
        assertTrue(awaitConnected())
    }

    @Test fun noHandshakeCloseKeepsSocketOpenAndLaterBytesStartANewTransport() {
        val inbound = LinkedBlockingQueue<ByteArray>()
        Fixture(onTransport = { transport ->
            transport.start({ bytes, size -> inbound.offer(bytes.copyOf(size)) }, {})
        }).use { fixture ->
            val listener = ServerListener()
            fixture.start(listener)
            listener.awaitSocket()
            fixture.store.barkDevice = "dev"
            fixture.store.barkKey = "k".repeat(32)
            fixture.listenerPeerUp(listener)
            val first = fixture.awaitTransport()

            first.close()

            assertTrue(fixture.client.connected)
            assertTrue(fixture.client.peerUp)
            assertTrue(fixture.client.canPush)
            assertFalse(fixture.scheduler.hasScheduled(100))
            assertNull(listener.closingCodes.poll(100, TimeUnit.MILLISECONDS))
            assertEquals(1, fixture.server.requestCount)

            listener.sendBinary(byteArrayOf(4, 5))
            val replacement = fixture.awaitTransport()
            assertNotEquals(first, replacement)
            assertArrayEquals(byteArrayOf(4, 5), inbound.poll(5, TimeUnit.SECONDS))
            assertTrue(fixture.client.connected)
            assertTrue(fixture.client.peerUp)
            assertEquals(1, fixture.server.requestCount)
        }
    }

    @Test fun lateLocalCloseFromReplacedTransportCannotCloseItsReplacement() = withFixture {
        val listener = ServerListener()
        start(listener)
        listener.awaitSocket()
        listenerPeerUp(listener)
        val oldTransport = awaitTransport()
        val oldCloseEntered = CountDownLatch(1)
        val releaseOldClose = CountDownLatch(1)
        oldTransport.start({ _, _ -> }, {
            oldCloseEntered.countDown()
            releaseOldClose.await(5, TimeUnit.SECONDS)
        })
        val closeThread = Thread { oldTransport.close() }.apply { start() }
        assertTrue(oldCloseEntered.await(5, TimeUnit.SECONDS))

        listener.sendText("""{"t":"peer","up":true}""")
        val replacement = awaitTransport()
        releaseOldClose.countDown()
        closeThread.join(5_000)
        assertFalse(closeThread.isAlive)
        assertTrue(client.connected)
        assertTrue(client.peerUp)
        assertFalse(scheduler.hasScheduled(100))

        val received = LinkedBlockingQueue<ByteArray>()
        replacement.start({ bytes, size -> received.offer(bytes.copyOf(size)) }, {})
        listener.sendBinary(byteArrayOf(7))
        assertArrayEquals(byteArrayOf(7), received.poll(5, TimeUnit.SECONDS))
    }

    @Test fun stopPreventsLateSocketEndFromSchedulingReconnect() = withFixture {
        val listener = ServerListener().apply { autoClose = false }
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()

        client.stop()
        assertEquals(1000, listener.closingCodes.poll(5, TimeUnit.SECONDS))
        listener.socket.get()!!.close(1000, "server end")
        assertTrue(listener.closed.await(5, TimeUnit.SECONDS))

        assertFalse(scheduler.hasScheduled(100))
        assertEquals(1, server.requestCount)
    }

    @Test fun relayListenersCanBeRemoved() = withFixture {
        val calls = AtomicInteger()
        val listener: () -> Unit = { calls.incrementAndGet(); Unit }

        client.addListener(listener)
        client.notifyChanged()
        client.removeListener(listener)
        client.notifyChanged()

        assertEquals(1, calls.get())
    }

    @Test fun lazyPushDoesNotBuildPayloadWithoutConnectedSocket() = withFixture {
        store.barkDevice = "dev"
        store.barkKey = "k".repeat(32)
        var built = false

        assertFalse(client.pushLazy({ built = true; "{}" }))
        assertFalse(built)
    }

    @Test fun pushWithoutBarkConfigurationSendsNothing() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()

        assertFalse(client.push("{}"))
        assertNull(listener.textMessages.poll(100, TimeUnit.MILLISECONDS))
    }

    @Test fun pushWithoutRoomConfigurationSendsNothing() = withFixture {
        val listener = ServerListener()
        start(listener)
        assertTrue(awaitConnected())
        listener.awaitSocket()
        store.barkDevice = "dev"
        store.barkKey = "k".repeat(32)
        store.config = null

        assertFalse(client.push("{}"))
        assertNull(listener.textMessages.poll(100, TimeUnit.MILLISECONDS))
    }

    @Test fun socketLossSchedulesOneSecondReconnect() = withFixture {
        val first = ServerListener()
        start(first)
        assertTrue(awaitConnected())
        first.awaitSocket()
        val second = ServerListener()
        enqueue(second)

        first.socket.get()!!.close(1000, "server restart")
        // The socket-close event must schedule the reconnect before the queued task is run.
        val reconnectTask = scheduler.await(1_000L)
        reconnectTask()
        val secondRequest = requireNotNull(server.takeRequest(5, TimeUnit.SECONDS))

        assertEquals("/v1/rooms/${"r".repeat(22)}/ws?role=phone", secondRequest.path)
        assertEquals("Bearer phone-secret", secondRequest.getHeader("Authorization"))
        assertTrue(awaitConnected())
    }

    @Test fun failedConnectLogsFailureAndReconnect() = withFixture {
        server.enqueue(MockResponse().setResponseCode(503))

        client.start()
        requireNotNull(server.takeRequest(5, TimeUnit.SECONDS))
        scheduler.await(1_000L)

        assertTrue(logs.any { it.startsWith("relay: failed ") })
        assertTrue(logs.contains("relay: reconnect in 1000 ms"))
    }

    @Test fun reconnectDoesNotResolveOldPushWithNewSocketResult() = withFixture {
        val first = ServerListener()
        start(first)
        assertTrue(awaitConnected())
        first.awaitSocket()
        store.barkDevice = "dev"
        store.barkKey = "k".repeat(32)
        val oldResult = LinkedBlockingQueue<Pair<Boolean, Int>>()
        assertTrue(client.push("old") { sent, status -> oldResult.offer(sent to status) })
        assertNotNull(first.textMessages.poll(5, TimeUnit.SECONDS))

        val second = ServerListener()
        enqueue(second)
        first.socket.get()!!.close(1000, "server restart")
        scheduler.await(1_000L)()
        requireNotNull(server.takeRequest(5, TimeUnit.SECONDS))
        assertTrue(awaitConnected())
        second.awaitSocket()

        val newResult = LinkedBlockingQueue<Pair<Boolean, Int>>()
        assertTrue(client.push("new") { sent, status -> newResult.offer(sent to status) })
        val newFrame = JSONObject(requireNotNull(second.textMessages.poll(5, TimeUnit.SECONDS)))
        second.sendText("""{"t":"pushed","id":"${newFrame.getString("id")}","sent":true,"status":201}""")

        assertEquals(true to 201, newResult.poll(5, TimeUnit.SECONDS))
        assertNull(oldResult.poll(100, TimeUnit.MILLISECONDS))
    }

    private fun withFixture(block: Fixture.() -> Unit) {
        Fixture().use { block(it) }
    }

    private class FakeStore : RelayPrefs {
        override var config: RelayConfig? = null
        override var barkDevice: String? = null
        override var barkKey: String? = null
        override var lastPush: RelayPushResult? = null
        override fun clear() { config = null; barkDevice = null; barkKey = null; lastPush = null }
    }

    private class Scheduled(val delayMs: Long, val block: () -> Unit)

    private class TestScheduler {
        private val scheduled = LinkedBlockingQueue<Scheduled>()
        fun schedule(delayMs: Long, block: () -> Unit) { scheduled.offer(Scheduled(delayMs, block)) }
        fun await(delayMs: Long): () -> Unit {
            val next = requireNotNull(scheduled.poll(5, TimeUnit.SECONDS)) { "no reconnect scheduled" }
            assertEquals(delayMs, next.delayMs)
            return next.block
        }
        fun hasScheduled(timeoutMs: Long): Boolean = scheduled.poll(timeoutMs, TimeUnit.MILLISECONDS) != null
    }

    private class ServerListener : WebSocketListener() {
        val socket = java.util.concurrent.atomic.AtomicReference<WebSocket?>()
        val opened = CountDownLatch(1)
        val textMessages = LinkedBlockingQueue<String>()
        val binaryMessages = LinkedBlockingQueue<ByteArray>()
        val closingCodes = LinkedBlockingQueue<Int>()
        val closed = CountDownLatch(1)
        @Volatile var autoClose = true

        override fun onOpen(webSocket: WebSocket, response: okhttp3.Response) {
            socket.set(webSocket)
            opened.countDown()
        }

        override fun onMessage(webSocket: WebSocket, text: String) { textMessages.offer(text) }
        override fun onMessage(webSocket: WebSocket, bytes: ByteString) { binaryMessages.offer(bytes.toByteArray()) }
        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            closingCodes.offer(code)
            if (autoClose) webSocket.close(code, reason)
        }
        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { closed.countDown() }

        fun awaitSocket() { assertTrue(opened.await(5, TimeUnit.SECONDS)) }
        fun sendText(text: String) { requireNotNull(socket.get()).send(text) }
        fun sendBinary(bytes: ByteArray) { requireNotNull(socket.get()).send(ByteString.of(*bytes)) }
    }

    private inner class Fixture(
        private val onTransport: (Transport) -> Unit = {},
        private val onSignal: (JSONObject) -> Unit = {},
    ) : AutoCloseable {
        val server = MockWebServer()
        val store = FakeStore()
        val scheduler = TestScheduler()
        val logs = CopyOnWriteArrayList<String>()
        val http = OkHttpClient()
        val transports = CopyOnWriteArrayList<Transport>()
        private val transportEvents = LinkedBlockingQueue<Transport>()
        val stateChanges = LinkedBlockingQueue<Pair<Boolean, Boolean>>()
        val client: RelayClient

        init {
            server.start()
            store.config = RelayConfig(server.url("/").toString().trimEnd('/'), "r".repeat(22), "phone-secret", "client-secret")
            client = RelayClient(store, http, {
                transports += it
                onTransport(it)
                transportEvents.offer(it)
                }, scheduler::schedule, log = { event -> logs.add(event) }, onSignal = onSignal)
            client.addListener { stateChanges.offer(client.connected to client.peerUp) }
        }

        fun enqueue(listener: ServerListener) {
            server.enqueue(MockResponse().withWebSocketUpgrade(listener))
        }

        fun start(listener: ServerListener): RecordedRequest {
            enqueue(listener)
            client.start()
            return requireNotNull(server.takeRequest(5, TimeUnit.SECONDS)) { "WebSocket upgrade request missing" }
        }

        fun awaitConnected(expected: Boolean = true): Boolean {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (System.nanoTime() < deadline) {
                val state = stateChanges.poll(deadline - System.nanoTime(), TimeUnit.NANOSECONDS) ?: return false
                if (state.first == expected) return true
            }
            return false
        }

        fun awaitTransport(): Transport = requireNotNull(transportEvents.poll(5, TimeUnit.SECONDS)) { "transport not created" }
        fun listenerPeerUp(listener: ServerListener) {
            listener.sendText("""{"t":"peer","up":true}""")
        }

        override fun close() {
            client.stop()
            http.dispatcher.executorService.shutdownNow()
            http.connectionPool.evictAll()
            server.shutdown()
        }
    }
}
