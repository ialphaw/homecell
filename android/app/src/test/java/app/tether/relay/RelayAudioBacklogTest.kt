package app.tether.relay

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayAudioBacklogTest {
    @Test fun dropsAudioWhenMoreThanThreeFramesAreStillInFlight() {
        val backlog = RelayAudioBacklog()

        for (frame in 0 until 4) {
            assertFalse(backlog.shouldDropAudio(frame * 20L, (frame * 100).toLong()))
            backlog.sent(bytes = 100, audio = true, atMillis = frame * 20L)
            backlog.observe((frame + 1) * 100L)
        }

        assertEquals(4, backlog.inFlightAudioFrames)
        assertTrue(backlog.shouldDropAudio(80L, 400L))
        assertEquals(1L, backlog.droppedAudioFrames)
    }

    @Test fun dropsAudioWhenOldestInFlightFrameIsOver200msOld() {
        val backlog = RelayAudioBacklog()
        backlog.sent(bytes = 100, audio = true, atMillis = 0L)
        backlog.observe(100L)

        assertFalse(backlog.shouldDropAudio(200L, 100L))
        assertTrue(backlog.shouldDropAudio(201L, 100L))
        assertEquals(1L, backlog.droppedAudioFrames)
    }

    @Test fun completedSocketWritesLeaveTheInFlightBacklog() {
        val backlog = RelayAudioBacklog()
        backlog.sent(bytes = 100, audio = true, atMillis = 0L)
        backlog.sent(bytes = 100, audio = true, atMillis = 20L)
        backlog.observe(100L)

        assertEquals(1, backlog.inFlightAudioFrames)
        assertFalse(backlog.shouldDropAudio(220L, 100L))
        assertEquals(0L, backlog.droppedAudioFrames)
    }
}
