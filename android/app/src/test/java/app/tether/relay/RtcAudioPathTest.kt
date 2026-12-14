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
    @Test fun anOpenRtcPathIsParkedOnlyForABridgedCall() {
        assertEquals(RtcLinkDropDisposition.PARK, rtcLinkDropDisposition(bridgedCall = true, dataChannelOpen = true))
        assertEquals(RtcLinkDropDisposition.CLOSE, rtcLinkDropDisposition(bridgedCall = false, dataChannelOpen = true))
        assertEquals(RtcLinkDropDisposition.CLOSE, rtcLinkDropDisposition(bridgedCall = true, dataChannelOpen = false))
    }

    @Test fun aHealthyRtcPathReattachesOnlyToItsOriginalPeer() {
        assertEquals(RtcLinkBackDisposition.REATTACH, rtcLinkBackDisposition(samePeerKey = true, channelHealthy = true))
        assertEquals(RtcLinkBackDisposition.REOFFER, rtcLinkBackDisposition(samePeerKey = false, channelHealthy = true))
        assertEquals(RtcLinkBackDisposition.REOFFER, rtcLinkBackDisposition(samePeerKey = true, channelHealthy = false))
    }

    @Test fun offerForExistingAttemptIsTreatedAsIceRestart() {
        assertEquals(RtcOfferDisposition.ICE_RESTART, rtcOfferDisposition("attempt-1", "attempt-1"))
        assertEquals(RtcOfferDisposition.NEW_ATTEMPT, rtcOfferDisposition("attempt-1", "attempt-2"))
        assertEquals(RtcOfferDisposition.NEW_ATTEMPT, rtcOfferDisposition(null, "attempt-1"))
    }
    @Test fun reconnectsCountOnlyFullAttemptsAfterFailure() {
        val tracker = RtcReconnectTracker()

        assertFalse(tracker.startedAfterFailure())
        tracker.attemptFailed()
        assertTrue(tracker.startedAfterFailure())
        assertFalse(tracker.startedAfterFailure())

        tracker.attemptFailed()
        tracker.reset()
        assertFalse(tracker.startedAfterFailure())
    }

    @Test fun disconnectedIceWaitsTwoSecondsForTheSameAttemptRestartBeforeFailing() {
        val grace = RtcIceDisconnectGrace()
        grace.disconnected(100L)

        assertEquals(RtcOfferDisposition.ICE_RESTART, rtcOfferDisposition("attempt-1", "attempt-1"))
        assertFalse(grace.shouldFail(2_099L))
        assertTrue(grace.shouldFail(2_100L))
    }

    @Test fun restoredIceCancelsTheDisconnectFailureDeadline() {
        val grace = RtcIceDisconnectGrace()
        grace.disconnected(100L)
        grace.reconnected()

        assertFalse(grace.shouldFail(10_000L))
    }


    @Test fun sendsWheneverRtcChannelIsOpenEvenWhenHealthExpires() {
        val health = RtcHealth()
        val router = RtcAudioRouter(health)
        var channelOpen = false
        var rtcSends = 0
        fun send(at: Long) = router.send(at) { rtcSends++; channelOpen }

        assertFalse(send(0)) // closed before the channel has opened
        assertEquals(1, rtcSends)
        assertEquals(0L, router.switches)

        channelOpen = true
        assertTrue(send(10)) // channel open; health is not required for sending
        assertEquals(1L, router.switches)

        router.channelOpened(20)
        router.received(20)
        assertTrue(send(21))
        assertTrue(send(1021)) // health expired, but the channel is still open
        assertEquals(1L, router.switches)

        channelOpen = false
        assertFalse(send(1022))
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
