package app.tether.link

import app.tether.core.Message
import app.tether.core.Proto
import app.tether.core.RecordReader
import app.tether.core.SecureSession
import app.tether.screens.ScreenRunner
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RuntimeEnvironment

@RunWith(ScreenRunner::class)
class ConnectionAudioBacklogTest {
    private val sendKey = ByteArray(32) { 1 }
    private val receiveKey = ByteArray(32) { 2 }

    @Test fun refusingAudioDoesNotConsumeARecordCounter() {
        val transport = RefusingAudioTransport()
        val connection = Connection(transport, Keys(RuntimeEnvironment.getApplication()), object : ConnectionListener {
            override fun onEstablished(c: Connection, newlyPaired: Boolean) = Unit
            override fun onMessage(c: Connection, m: Message) = Unit
            override fun onAudio(c: Connection, payload: ByteArray) = Unit
            override fun onClosed(c: Connection) = Unit
        })
        val tx = SecureSession(sendKey, receiveKey)
        val rx = SecureSession(receiveKey, sendKey)
        setField(connection, "session", tx)
        val state = Connection::class.java.getDeclaredField("state").apply { isAccessible = true }
        state.set(connection, state.type.enumConstants!!.single { (it as Enum<*>).name == "UP" })
        val writer = Connection::class.java.getDeclaredMethod("writerLoop").apply { isAccessible = true }
        val thread = Thread { writer.invoke(connection) }.apply { start() }

        try {
            connection.sendAudio(byteArrayOf(7, 8, 9))
            connection.send(Message("ping"))

            val bytes = transport.written.poll(2, TimeUnit.SECONDS)
            assertNotNull("control record was not written", bytes)
            val records = RecordReader().apply { append(bytes!!) }
            val record = records.next()
            assertNotNull(record)
            val (channel, payload) = rx.open(record!!)
            assertEquals(1, connection.audioDelay.overflow)
            assertEquals(1L, connection.relayAudioDroppedBacklog)
            assertEquals(Proto.CH_CONTROL, channel)
            assertEquals("ping", Message.parse(payload).t)
        } finally {
            connection.close("test complete")
            thread.join(2_000)
        }
    }

    private fun setField(target: Any, name: String, value: Any) {
        target.javaClass.getDeclaredField(name).apply { isAccessible = true }.set(target, value)
    }

    private class RefusingAudioTransport : Transport {
        override val label = "test"
        override val address = "test"
        override val audioDroppedForBacklog: Long get() = droppedAudio.get()
        override fun start(onBytes: (ByteArray, Int) -> Unit, onClosed: () -> Unit) = Unit
        override fun shouldDropAudio(): Boolean = refuseNextAudio.compareAndSet(true, false).also {
            if (it) droppedAudio.incrementAndGet()
        }
        override fun write(bytes: ByteArray) { written.offer(bytes) }
        override fun write(bytes: ByteArray, audio: Boolean) { write(bytes) }
        override fun close() = Unit

        val written = LinkedBlockingQueue<ByteArray>()
        private val refuseNextAudio = AtomicBoolean(true)
        private val droppedAudio = AtomicLong()
    }
}
