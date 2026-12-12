package app.tether.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RtcAudioTest {
    private val key = ByteArray(32) { it.toByte() }
    private val plaintext = byteArrayOf(1, 2, 3, 4)

    private fun cipher() = RtcAudioCipher(key, key)

    private fun expectReason(reason: RtcAudioException.Reason, block: () -> Unit) {
        try {
            block()
            throw AssertionError("expected $reason")
        } catch (e: RtcAudioException) {
            assertEquals(reason, e.reason)
        }
    }

    @Test fun roundTripsAudioAndKeepalive() {
        val sender = cipher()
        val receiver = cipher()

        val (audioType, audio) = receiver.open(sender.seal(RtcPacketType.AUDIO, plaintext))
        assertEquals(RtcPacketType.AUDIO, audioType)
        assertArrayEquals(plaintext, audio)

        val (keepaliveType, keepalive) = receiver.open(sender.seal(RtcPacketType.KEEPALIVE, byteArrayOf()))
        assertEquals(RtcPacketType.KEEPALIVE, keepaliveType)
        assertArrayEquals(byteArrayOf(), keepalive)
    }

    @Test fun tamperingWithTypeCounterCiphertextOrTagFailsAuthentication() {
        val mutations: List<(ByteArray) -> Unit> = listOf(
            { it[0] = RtcPacketType.KEEPALIVE.code.toByte() },
            { it[8] = 1 },
            { it[9] = (it[9].toInt() xor 1).toByte() },
            { it[it.lastIndex] = (it[it.lastIndex].toInt() xor 1).toByte() },
        )
        for (mutate in mutations) {
            val packet = cipher().seal(RtcPacketType.AUDIO, plaintext)
            mutate(packet)
            expectReason(RtcAudioException.Reason.AUTH_FAILED) { cipher().open(packet) }
        }
    }

    @Test fun truncatedPacketsAreMalformedAndCounted() {
        val receiver = cipher()
        expectReason(RtcAudioException.Reason.MALFORMED) { receiver.open(ByteArray(24)) }
        assertEquals(1, receiver.rejected)
    }

    @Test fun replayIsRejectedAndCounted() {
        val sender = cipher()
        val receiver = cipher()
        val packet = sender.seal(RtcPacketType.AUDIO, plaintext)
        receiver.open(packet)

        expectReason(RtcAudioException.Reason.REPLAY) { receiver.open(packet) }
        assertEquals(1, receiver.rejected)
    }

    @Test fun outOfOrderPacketsWithinWindowAreAcceptedOnceAndOlderPacketsAreRejected() {
        val sender = cipher()
        val receiver = cipher()
        val packets = (0..256).map { sender.seal(RtcPacketType.AUDIO, byteArrayOf(it.toByte())) }

        assertEquals(byteArrayOf(255.toByte()).toList(), receiver.open(packets[255]).second.toList())
        assertArrayEquals(byteArrayOf(0), receiver.open(packets[0]).second)
        expectReason(RtcAudioException.Reason.REPLAY) { receiver.open(packets[0]) }
        receiver.open(packets[256])
        expectReason(RtcAudioException.Reason.REPLAY) { receiver.open(packets[0]) }
        assertArrayEquals(byteArrayOf(1), receiver.open(packets[1]).second)
    }

    @Test fun sendCounterAdvancesOncePerSealedPacket() {
        val sender = cipher()
        assertEquals(0L, sender.sendCounter)
        sender.seal(RtcPacketType.AUDIO, plaintext)
        assertEquals(1L, sender.sendCounter)
        sender.seal(RtcPacketType.KEEPALIVE, byteArrayOf())
        assertEquals(2L, sender.sendCounter)
    }

    @Test fun secureSessionRtcCipherUsesTheSessionDirectionKeys() {
        val c2pKey = ByteArray(32) { (it + 1).toByte() }
        val p2cKey = ByteArray(32) { (it + 33).toByte() }
        val client = SecureSession(c2pKey, p2cKey).rtcAudioCipher()
        val phone = SecureSession(p2cKey, c2pKey).rtcAudioCipher()

        assertArrayEquals(plaintext, phone.open(client.seal(RtcPacketType.AUDIO, plaintext)).second)
    }

    @Test fun healthTracksOpenReceiveTimeoutAndCloseTime() {
        val health = RtcHealth()
        assertFalse(health.isHealthy(0))
        assertNull(health.unhealthyFor(0))

        health.channelOpened(100)
        assertFalse(health.isHealthy(100))
        assertNull(health.unhealthyFor(100))
        health.received(120)
        assertTrue(health.isHealthy(1120))
        assertNull(health.unhealthyFor(1120))
        assertFalse(health.isHealthy(1121))
        assertEquals(1L, health.unhealthyFor(1121))

        health.channelClosed(at = 900)
        assertFalse(health.isHealthy(900))
        assertEquals(100L, health.unhealthyFor(1000))
    }

    @Test fun retryDelayFollowsCappedExponentialSchedule() {
        assertEquals(2_000L, RtcRetry.delay(-1))
        assertEquals(2_000L, RtcRetry.delay(0))
        assertEquals(4_000L, RtcRetry.delay(1))
        assertEquals(8_000L, RtcRetry.delay(2))
        assertEquals(15_000L, RtcRetry.delay(3))
        assertEquals(15_000L, RtcRetry.delay(20))
    }

    @Test fun signalIdsAreAsciiTokenSafeAndAtMost32Characters() {
        assertTrue(RtcSignal.isValidId("aZ09_-"))
        assertTrue(RtcSignal.isValidId("a".repeat(32)))
        assertFalse(RtcSignal.isValidId(""))
        assertFalse(RtcSignal.isValidId("a".repeat(33)))
        assertFalse(RtcSignal.isValidId("a b"))
        assertFalse(RtcSignal.isValidId("é"))
    }
}
