package app.tether.link

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UplinkSequenceTrackerTest {
    @Test fun slowerPathDuplicatesDoNotCountTowardCounterRestart() {
        val tracker = UplinkSequenceTracker()
        for (seq in 100..110) assertNotNull(tracker.accept(seq, (seq - 100) * 20L))

        // The second path trails the accepted path by one through ten frames; duplicates arrive within 200 ms.
        for (seq in 109 downTo 100) repeat(2) { assertNull(tracker.accept(seq, 200L)) }

        // Only new, unseen backwards frames advance the restart heuristic.
        assertNull(tracker.accept(99, 201L))
        assertNull(tracker.accept(98, 202L))
    }

    @Test fun threeGenuinelyUnseenBehindFramesRestartTheCounter() {
        val tracker = UplinkSequenceTracker()
        for (seq in 100..110) assertNotNull(tracker.accept(seq, (seq - 100) * 20L))

        assertNull(tracker.accept(99, 201L))
        assertNull(tracker.accept(98, 202L))
        val restarted = tracker.accept(97, 203L)

        assertNotNull(restarted)
        assertEquals(110, restarted!!.previousSeq)
        assertTrue(restarted.restarted)
        assertEquals(0, restarted.missingFrames)
    }

    @Test fun staleCounterValuesCanStartANewSequenceEpoch() {
        val tracker = UplinkSequenceTracker()
        for (seq in 0..300) assertNotNull(tracker.accept(seq, seq * 20L))

        val restartAt = 300L * 20 + 3_000
        assertNull(tracker.accept(0, restartAt))
        assertNull(tracker.accept(1, restartAt + 20))
        val restarted = tracker.accept(2, restartAt + 40)

        assertNotNull(restarted)
        assertTrue(restarted!!.restarted)
        assertEquals(300, restarted.previousSeq)
        val acceptedAfterRestart = tracker.accept(3, restartAt + 60)
        assertNotNull(acceptedAfterRestart)
        assertTrue(!acceptedAfterRestart!!.restarted)
    }

    @Test fun oneAndTwoMissingFramesRequestFecWithTheRequiredConcealmentOrder() {
        val tracker = UplinkSequenceTracker()
        tracker.accept(100, 0)

        val oneMissing = tracker.accept(102, 20)!!
        assertEquals(1, oneMissing.missingFrames)
        assertEquals(UplinkRecoveryPlan.FEC_ONLY, oneMissing.recoveryPlan)

        val twoMissing = tracker.accept(105, 40)!!
        assertEquals(2, twoMissing.missingFrames)
        assertEquals(UplinkRecoveryPlan.CONCEAL_THEN_FEC, twoMissing.recoveryPlan)

        val moreMissing = tracker.accept(109, 60)!!
        assertEquals(3, moreMissing.missingFrames)
        assertEquals(UplinkRecoveryPlan.NONE, moreMissing.recoveryPlan)
    }
}
