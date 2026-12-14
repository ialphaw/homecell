package app.tether.link

/** Which concealment/FEC work to do before decoding the next accepted frame. */
internal enum class UplinkRecoveryPlan { NONE, FEC_ONLY, CONCEAL_THEN_FEC }

internal data class UplinkSequenceDecision(
    val missingFrames: Int,
    val previousSeq: Int? = null,
    val restarted: Boolean = false,
    val droppedLate: Boolean = false,
) {
    val recoveryPlan: UplinkRecoveryPlan
        get() = when (missingFrames) {
            1 -> UplinkRecoveryPlan.FEC_ONLY
            2 -> UplinkRecoveryPlan.CONCEAL_THEN_FEC
            else -> UplinkRecoveryPlan.NONE
        }
}

/**
 * De-duplicates recent dual-path copies and separates genuinely new backwards frames from delayed copies. Sequence
 * state is reset for each call. The fixed recent window avoids allocating on the per-frame receive path.
 */
internal class UplinkSequenceTracker {
    private val recent = IntArray(WINDOW) { -1 }
    private val recentAtMs = LongArray(WINDOW)
    private var recentNext = 0
    private var lastSeq = -1
    private var backwards = 0
    private var lastDuplicateAtMs: Long? = null

    fun reset() {
        recent.fill(-1)
        recentAtMs.fill(0)
        recentNext = 0
        lastSeq = -1
        backwards = 0
        lastDuplicateAtMs = null
    }

    /** Null means a duplicate, a just-trailed alternate-path frame, or an unseen frame within the late window. */
    fun accept(seq: Int, nowMs: Long): UplinkSequenceDecision? {
        val current = seq and SEQUENCE_MASK
        val previous = lastSeq.takeIf { it >= 0 }
        if (hasSeenRecently(current, nowMs)) {
            lastDuplicateAtMs = nowMs
            return null
        }
        remember(current, nowMs)

        val gap = if (previous == null) 1 else (current - previous) and SEQUENCE_MASK
        if (previous != null && gap > HALF_SEQUENCE_SPACE) {
            if (++backwards < RESTART_AFTER) {
                return if (isLate(previous, current) && !justObservedAlternatePathCopy(nowMs)) {
                    UplinkSequenceDecision(missingFrames = 0, previousSeq = previous, droppedLate = true)
                } else {
                    null
                }
            }
            backwards = 0
            lastSeq = current
            return UplinkSequenceDecision(missingFrames = 0, previousSeq = previous, restarted = true)
        }

        backwards = 0
        lastSeq = current
        return UplinkSequenceDecision(missingFrames = gap - 1)
    }

    private fun isLate(previous: Int?, current: Int): Boolean {
        if (previous == null) return false
        val behind = (previous - current) and SEQUENCE_MASK
        return behind in 1 until HALF_SEQUENCE_SPACE && behind.toLong() * FRAME_MS > MAX_LATE_MS
    }

    /** After a duplicate proves another path is still trailing, don't count its just-arriving frames as late drops. */
    private fun justObservedAlternatePathCopy(nowMs: Long): Boolean =
        lastDuplicateAtMs?.let { nowMs - it in 0..ALTERNATE_PATH_GRACE_MS } == true

    private fun hasSeenRecently(seq: Int, nowMs: Long): Boolean {
        for (i in recent.indices) {
            if (recent[i] == seq) {
                val ageMs = nowMs - recentAtMs[i]
                if (ageMs >= 0L && ageMs <= DUPLICATE_MS) return true
            }
        }
        return false
    }

    private fun remember(seq: Int, nowMs: Long) {
        recent[recentNext] = seq
        recentAtMs[recentNext] = nowMs
        recentNext = (recentNext + 1) % recent.size
    }

    private companion object {
        const val WINDOW = 512
        const val SEQUENCE_MASK = 0xffff
        const val HALF_SEQUENCE_SPACE = 0x8000
        const val RESTART_AFTER = 3
        const val DUPLICATE_MS = 2_000L
        const val FRAME_MS = 20L
        const val MAX_LATE_MS = 200L
        const val ALTERNATE_PATH_GRACE_MS = 200L
    }
}
