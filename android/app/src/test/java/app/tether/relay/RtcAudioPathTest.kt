package app.tether.relay

import app.tether.core.RtcAudioCipher
import app.tether.core.RtcPacketType
import app.tether.core.RtcHealth
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RtcAudioPathTest {
    @Test fun routingFallsBackWhenHealthExpiresAndCountsActualPathChanges() {
        val health = RtcHealth()
        val router = RtcAudioRouter(health)
        var rtcSends = 0

        assertFalse(router.send(0) { rtcSends++; true })
        assertEquals(0, rtcSends)
        assertEquals(0L, router.switches)

        router.channelOpened(10)
        router.received(10)
        assertFalse(router.send(10) { rtcSends++; false })
        assertEquals(0L, router.switches)
        assertTrue(router.send(11) { rtcSends++; true })
        assertEquals(1L, router.switches)

        assertFalse(router.send(1011) { rtcSends++; true })
        assertEquals(2, rtcSends)
        assertEquals(2L, router.switches)
    }

    @Test fun keepaliveCadenceAllowsScheduledTicksAt200ms() {
        val cadence = RtcKeepaliveCadence()

        assertTrue(cadence.due(0))
        assertFalse(cadence.due(199))
        assertTrue(cadence.due(200))
        assertFalse(cadence.due(399))
        assertTrue(cadence.due(400))
    }

    @Test fun rtcSendGuardFallsBackWhenClosedOrSenderThrows() {
        var senderCalled = false

        assertFalse(guardedRtcSend(closed = true) {
            senderCalled = true
            true
        })
        assertFalse(senderCalled)
        assertFalse(guardedRtcSend(closed = false) {
            throw IllegalStateException("data channel was disposed")
        })
    }

    @Test fun validEncryptedAudioPacketDeliversTheExactAudioFrameBytes() {
        val keyA = ByteArray(32) { it.toByte() }
        val keyB = ByteArray(32) { (it + 32).toByte() }
        val sender = RtcAudioCipher(keyA, keyB)
        val receiver = RtcAudioCipher(keyB, keyA)
        val health = RtcHealth()
        val router = RtcAudioRouter(health)
        router.channelOpened(0)
        val delivered = mutableListOf<ByteArray>()
        val incoming = RtcAudioPacketReceiver(receiver, router) { delivered += it }
        val frame = byteArrayOf(1, 0, 7, 1, 2, 3, 4)

        assertTrue(incoming.receive(sender.seal(RtcPacketType.AUDIO, frame), 40))
        assertEquals(1, delivered.size)
        assertArrayEquals(frame, delivered.single())
        assertTrue(router.isHealthy(40))
    }

    @Test fun unauthenticatedAudioPacketIsDroppedAndCountedWithoutRefreshingHealth() {
        val keyA = ByteArray(32) { it.toByte() }
        val keyB = ByteArray(32) { (it + 32).toByte() }
        val sender = RtcAudioCipher(keyA, keyB)
        val receiver = RtcAudioCipher(keyB, keyA)
        val router = RtcAudioRouter(RtcHealth())
        router.channelOpened(0)
        val incoming = RtcAudioPacketReceiver(receiver, router) { error("bad audio must not be delivered") }
        val tampered = sender.seal(RtcPacketType.AUDIO, byteArrayOf(1, 0, 7, 9)).also {
            it[it.lastIndex] = (it.last().toInt() xor 1).toByte()
        }

        assertFalse(incoming.receive(tampered, 100))
        assertEquals(1L, incoming.rejected)
        assertFalse(router.isHealthy(100))
    }

    @Test fun validKeepaliveRefreshesHealthWithoutDeliveringAudio() {
        val keyA = ByteArray(32) { it.toByte() }
        val keyB = ByteArray(32) { (it + 32).toByte() }
        val sender = RtcAudioCipher(keyA, keyB)
        val receiver = RtcAudioCipher(keyB, keyA)
        val router = RtcAudioRouter(RtcHealth())
        router.channelOpened(0)
        val incoming = RtcAudioPacketReceiver(receiver, router) { error("keepalive is not audio") }

        assertTrue(incoming.receive(sender.seal(RtcPacketType.KEEPALIVE, byteArrayOf()), 500))
        assertTrue(router.isHealthy(1500))
        assertFalse(router.isHealthy(1501))
    }
}
