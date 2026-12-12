package app.tether.relay

import app.tether.link.Transport
import java.io.IOException

/** Ordered byte stream carried by one relay WebSocket peer session. */
class RelayTransport internal constructor(
    room: String,
    private val sendBytes: (ByteArray) -> Boolean,
    private val onLocalClose: () -> Unit,
) : Transport {
    override val label = "relay"
    override val address = "relay:$room"
    override val packets = false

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

    override fun write(bytes: ByteArray) {
        if (synchronized(lock) { closed }) throw IOException("closed")
        if (!sendBytes(bytes)) throw IOException("closed")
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
