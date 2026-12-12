package app.tether.core

import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Audio packet kinds carried on the unordered WebRTC data channel. */
enum class RtcPacketType(val code: Int) {
    AUDIO(1),
    KEEPALIVE(2),
}

class RtcAudioException(val reason: Reason) : Exception() {
    enum class Reason { MALFORMED, AUTH_FAILED, REPLAY, EXHAUSTED }
}

/** Authenticated, independently keyed audio records with a 256-packet replay window. */
class RtcAudioCipher(sendRecordKey: ByteArray, recvRecordKey: ByteArray) {
    private val sendKey = SecretKeySpec(deriveKey(sendRecordKey), "AES")
    private val recvKey = SecretKeySpec(deriveKey(recvRecordKey), "AES")
    private val lock = Any()
    private var sendCounterValue = 0L
    private var rejectedValue = 0
    private var highestReceived: Long? = null
    /** Bit zero is the highest received counter; four words retain the preceding 255 counters. */
    private val receivedWindow = LongArray(4)

    val sendCounter: Long
        get() = synchronized(lock) { sendCounterValue }

    val rejected: Int
        get() = synchronized(lock) { rejectedValue }

    fun seal(type: RtcPacketType, plaintext: ByteArray): ByteArray = synchronized(lock) {
        if (sendCounterValue >= PACKET_LIMIT) throw RtcAudioException(RtcAudioException.Reason.EXHAUSTED)

        val counterBytes = counterBytes(sendCounterValue)
        val aad = ByteArray(9)
        aad[0] = type.code.toByte()
        counterBytes.copyInto(aad, destinationOffset = 1)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, sendKey, GCMParameterSpec(128, nonce(counterBytes)))
        cipher.updateAAD(aad)
        val encrypted = cipher.doFinal(plaintext)
        val packet = ByteArray(9 + encrypted.size)
        packet[0] = type.code.toByte()
        counterBytes.copyInto(packet, destinationOffset = 1)
        encrypted.copyInto(packet, destinationOffset = 9)
        sendCounterValue++
        packet
    }

    fun open(packet: ByteArray): Pair<RtcPacketType, ByteArray> = synchronized(lock) {
        if (packet.size < MIN_PACKET_SIZE) malformed()
        val type = when (packet[0].toInt() and 0xff) {
            RtcPacketType.AUDIO.code -> RtcPacketType.AUDIO
            RtcPacketType.KEEPALIVE.code -> RtcPacketType.KEEPALIVE
            else -> malformed()
        }
        val counter = readCounter(packet)
        if (isReplay(counter)) {
            rejectedValue++
            throw RtcAudioException(RtcAudioException.Reason.REPLAY)
        }

        val aad = ByteArray(9)
        aad[0] = packet[0]
        packet.copyInto(aad, destinationOffset = 1, startIndex = 1, endIndex = 9)
        val plaintext = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, recvKey, GCMParameterSpec(128, nonceFromPacket(packet)))
            cipher.updateAAD(aad)
            cipher.doFinal(packet, 9, packet.size - 9)
        } catch (_: Exception) {
            rejectedValue++
            throw RtcAudioException(RtcAudioException.Reason.AUTH_FAILED)
        }

        markReceived(counter)
        type to plaintext
    }

    private fun malformed(): Nothing {
        rejectedValue++
        throw RtcAudioException(RtcAudioException.Reason.MALFORMED)
    }

    private fun readCounter(packet: ByteArray): Long {
        // Counters are limited to 32 bits; this also rejects the unsigned 64-bit values that do not fit in Long.
        for (index in 1..4) if (packet[index] != 0.toByte()) malformed()
        var counter = 0L
        for (index in 5..8) counter = (counter shl 8) or (packet[index].toLong() and 0xff)
        return counter
    }

    private fun nonceFromPacket(packet: ByteArray): ByteArray = ByteArray(12).also {
        packet.copyInto(it, destinationOffset = 4, startIndex = 1, endIndex = 9)
    }

    private fun isReplay(counter: Long): Boolean {
        val highest = highestReceived ?: return false
        if (counter > highest) return false
        val distance = highest - counter
        if (distance >= REPLAY_WINDOW_SIZE) return true
        val bit = 1L shl (distance % 64).toInt()
        return (receivedWindow[(distance / 64).toInt()] and bit) != 0L
    }

    private fun markReceived(counter: Long) {
        val highest = highestReceived
        if (highest == null) {
            highestReceived = counter
            receivedWindow[0] = 1L
            return
        }

        if (counter > highest) {
            val distance = (counter - highest).toInt()
            if (distance >= REPLAY_WINDOW_SIZE.toInt()) {
                receivedWindow.fill(0L)
            } else {
                val wordShift = distance / 64
                val bitShift = distance % 64
                for (index in 3 downTo 0) {
                    val source = index - wordShift
                    var shifted = 0L
                    if (source >= 0) {
                        shifted = receivedWindow[source] shl bitShift
                        if (bitShift > 0 && source > 0) {
                            shifted = shifted or (receivedWindow[source - 1] ushr (64 - bitShift))
                        }
                    }
                    receivedWindow[index] = shifted
                }
            }
            highestReceived = counter
            receivedWindow[0] = receivedWindow[0] or 1L
        } else {
            val distance = (highest - counter).toInt()
            receivedWindow[distance / 64] = receivedWindow[distance / 64] or (1L shl (distance % 64))
        }
    }

    companion object {
        private const val PACKET_LIMIT = 1L shl 32
        private const val REPLAY_WINDOW_SIZE = 256L
        private const val MIN_PACKET_SIZE = 25
        private val SALT = "tether-rtc".toByteArray(Charsets.UTF_8)
        private val INFO = "audio v1".toByteArray(Charsets.UTF_8)

        fun deriveKey(recordKey: ByteArray): ByteArray = P256.hkdf(SALT, recordKey, INFO, 32)

        private fun counterBytes(counter: Long): ByteArray = ByteArray(8) { index ->
            (counter ushr (56 - index * 8)).toByte()
        }

        private fun nonce(counterBytes: ByteArray): ByteArray = ByteArray(12).also {
            counterBytes.copyInto(it, destinationOffset = 4)
        }
    }
}

/** Channel liveness measured in caller-supplied milliseconds. */
class RtcHealth {
    private var open = false
    private var lastReceivedAt: Long? = null
    private var lastObservedAt: Long? = null
    private var closeTime: Long? = null

    fun channelOpened(at: Long) {
        open = true
        lastReceivedAt = null
        lastObservedAt = at
        closeTime = null
    }

    fun channelClosed() = channelClosed(lastObservedAt ?: 0L)

    fun channelClosed(at: Long) {
        if (open) closeTime = at
        open = false
        lastObservedAt = at
    }

    fun received(at: Long) {
        lastObservedAt = at
        if (open) lastReceivedAt = at
    }

    fun isHealthy(at: Long): Boolean {
        val received = lastReceivedAt ?: return false
        if (!open || at < received) return false
        return at - received <= 1_000L
    }

    fun unhealthyFor(at: Long): Long? {
        val received = lastReceivedAt ?: return null
        if (isHealthy(at)) return null

        val staleAt = received + 1_000L
        val closedAt = closeTime
        val unhealthyAt = if (closedAt != null && closedAt < staleAt) closedAt else staleAt
        return maxOf(0L, at - unhealthyAt)
    }
}

object RtcRetry {
    fun delay(attempt: Int): Long = when {
        attempt <= 0 -> 2_000L
        attempt == 1 -> 4_000L
        attempt == 2 -> 8_000L
        else -> 15_000L
    }
}

object RtcSignal {
    private val idPattern = Regex("[A-Za-z0-9_-]{1,32}")

    fun isValidId(id: String): Boolean = idPattern.matches(id)
}
