package app.tether.link

/** Which concealment/FEC work to do before decoding the next accepted frame. */
internal enum class UplinkRecoveryPlan { NONE, FEC_ONLY, CONCEAL_THEN_FEC }

internal data class UplinkSequenceDecision(
    val missingFrames: Int,
    val previousSeq: Int? = null,
    val restarted: Boolean = false,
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

    fun reset() {
        recent.fill(-1)
        recentAtMs.fill(0)
        recentNext = 0
        lastSeq = -1
        backwards = 0
    }

    /** Null means a recent duplicate or one of the first two genuinely-unseen frames behind the current sequence. */
    fun accept(seq: Int, nowMs: Long): UplinkSequenceDecision? {
        val current = seq and SEQUENCE_MASK
        if (hasSeenRecently(current, nowMs)) return null
        remember(current, nowMs)

        val previous = lastSeq
        val gap = if (previous < 0) 1 else (current - previous) and SEQUENCE_MASK
        if (previous >= 0 && gap > HALF_SEQUENCE_SPACE) {
            if (++backwards < RESTART_AFTER) return null
            backwards = 0
            lastSeq = current
            return UplinkSequenceDecision(missingFrames = 0, previousSeq = previous, restarted = true)
        }

        backwards = 0
        lastSeq = current
        return UplinkSequenceDecision(missingFrames = gap - 1)
    }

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
    }
}
