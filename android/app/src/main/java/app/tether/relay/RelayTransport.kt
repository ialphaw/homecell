package app.tether.relay

import app.tether.link.Transport
import java.io.IOException

/** Ordered byte stream carried by one relay WebSocket peer session. */
class RelayTransport internal constructor(
    room: String,
    private val sendBytes: (ByteArray, Boolean) -> RelayWriteResult,
    private val shouldDrop: () -> Boolean,
    private val onLocalClose: () -> Unit,
    private val droppedBacklog: () -> Long,
) : Transport {
    override val label = "relay"
    override val address = "relay:$room"
    override val packets = false
    override val audioDroppedForBacklog: Long get() = droppedBacklog()

    private val lock = Any()
    private var closed = false
    @Volatile var receivedAny = false
        private set
    private var started = false
    private var closeDelivered = false
    private var onBytes: ((ByteArray, Int) -> Unit)? = null
    private var onClosed: (() -> Unit)? = null

    /** Delivers the next socket frame on the WebSocket reader thread. */
    fun deliver(bytes: ByteArray) {
        val receiver = synchronized(lock) {
            if (closed) null else {
                receivedAny = true
                onBytes
            }
        }
        receiver?.invoke(bytes, bytes.size)
    }

    /** Marks a peer disconnect without asking the client to reconnect the socket itself. */
    fun peerGone() { markClosed(local = false) }

    override fun start(onBytes: (ByteArray, Int) -> Unit, onClosed: () -> Unit) {
        val closeCallback = synchronized(lock) {
            this.onBytes = onBytes
            this.onClosed = onClosed
            started = true
            takeCloseCallback()
        }
        closeCallback?.invoke()
    }

    override fun shouldDropAudio(): Boolean {
        if (synchronized(lock) { closed }) return false
        return shouldDrop()
    }

    override fun write(bytes: ByteArray) {
        write(bytes, audio = false)
    }

    override fun write(bytes: ByteArray, audio: Boolean) {
        if (synchronized(lock) { closed }) throw IOException("closed")
        if (sendBytes(bytes, audio) == RelayWriteResult.FAILED) throw IOException("closed")
    }

    override fun close() { markClosed(local = true) }

    private fun markClosed(local: Boolean) {
        val closeCallback = synchronized(lock) {
            if (closed) return
            closed = true
            takeCloseCallback()
        }
        if (local) {
            try {
                closeCallback?.invoke()
            } finally {
                onLocalClose()
            }
        } else {
            closeCallback?.invoke()
        }
    }


    private fun takeCloseCallback(): (() -> Unit)? {
        if (!closed || !started || closeDelivered) return null
        closeDelivered = true
        return onClosed
    }
}

internal enum class RelayWriteResult { SENT, FAILED }

/** Tracks accepted WebSocket writes until OkHttp's queue reports that their bytes have drained. */
internal class RelayAudioBacklog {
    private class Segment(var bytes: Long, val audio: Boolean, val atMillis: Long)

    private val pending = java.util.ArrayDeque<Segment>()
    private var queuedBytes = 0L
    private var audioFrames = 0
    private var droppedFrames = 0L

    val inFlightAudioFrames: Int
        @Synchronized get() = audioFrames
    val droppedAudioFrames: Long
        @Synchronized get() = droppedFrames

    @Synchronized
    fun shouldDropAudio(nowMillis: Long, socketQueueBytes: Long): Boolean {
        observeLocked(socketQueueBytes)
        val oldestAudio = pending.firstOrNull { it.audio }
        if (audioFrames <= MAX_AUDIO_FRAMES && (oldestAudio == null || nowMillis - oldestAudio.atMillis <= MAX_AUDIO_AGE_MS)) {
            return false
        }
        droppedFrames++
        return true
    }

    @Synchronized
    fun sent(bytes: Int, audio: Boolean, atMillis: Long) {
        if (bytes <= 0) return
        val last = pending.peekLast()
        if (!audio && last != null && !last.audio) {
            last.bytes += bytes
        } else {
            pending.addLast(Segment(bytes.toLong(), audio, atMillis))
        }
        queuedBytes += bytes
        if (audio) audioFrames++
    }

    @Synchronized
    fun observe(socketQueueBytes: Long) {
        observeLocked(socketQueueBytes)
    }

    private fun observeLocked(socketQueueBytes: Long) {
        val current = socketQueueBytes.coerceAtLeast(0L)
        while (true) {
            val head = pending.peekFirst() ?: return
            val trailingBytes = queuedBytes - head.bytes
            if (current <= trailingBytes) {
                pending.removeFirst()
                queuedBytes -= head.bytes
                if (head.audio) audioFrames--
                continue
            }
            val remainingHeadBytes = current - trailingBytes
            if (remainingHeadBytes < head.bytes) {
                queuedBytes -= head.bytes - remainingHeadBytes
                head.bytes = remainingHeadBytes
            }
            return
        }
    }

    private companion object {
        const val MAX_AUDIO_FRAMES = 3
        const val MAX_AUDIO_AGE_MS = 200L
    }
}
