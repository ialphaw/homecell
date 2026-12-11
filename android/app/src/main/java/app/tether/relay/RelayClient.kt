package app.tether.relay

import app.tether.link.Transport
import java.text.SimpleDateFormat
import java.util.Date
import java.util.LinkedHashMap
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString.Companion.toByteString
import org.json.JSONObject

/** Owns the phone-side relay WebSocket, its byte transport, reconnects and Bark push results. */
class RelayClient(
    private val store: RelayPrefs,
    private val http: OkHttpClient,
    private val onTransport: (Transport) -> Unit,
    private val schedule: (delayMs: Long, block: () -> Unit) -> Unit,
) {
    @Volatile var connected: Boolean = false
        private set
    @Volatile var peerUp: Boolean = false
        private set

    private val lock = Any()
    private val listeners = CopyOnWriteArrayList<() -> Unit>()
    private val pendingPushes = LinkedHashMap<String, ((sent: Boolean, status: Int) -> Unit)?>()
    private val pushIds = AtomicLong()
    private var running = false
    private var lifecycle = 0L
    private var connecting = false
    private var reconnectAttempt = 0
    private var socket: WebSocket? = null
    private var transport: RelayTransport? = null

    /** Starts one authenticated socket when a room is configured. */
    fun start() {
        val config = store.config ?: return
        val run = synchronized(lock) {
            if (running) return
            running = true
            reconnectAttempt = 0
            ++lifecycle
        }
        openSocket(config, run)
    }

    /** Stops the socket and invalidates any queued reconnect. */
    fun stop() {
        val stopped = synchronized(lock) {
            if (!running && socket == null && transport == null) return
            running = false
            ++lifecycle
            val oldSocket = socket
            val oldTransport = transport
            val changed = connected || peerUp
            socket = null
            transport = null
            connected = false
            peerUp = false
            pendingPushes.clear()
            Triple(oldSocket, oldTransport, changed)
        }
        stopped.second?.close()
        stopped.first?.close(1000, "relay stopped")
        if (stopped.third) notifyListeners()
    }

    /** Sends an encrypted Bark push only when both the room socket and Bark credentials are available. */
    fun push(
        json: String,
        force: Boolean = false,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushWhenReady({ json }, force, onResult)

    /** Builds an expensive push payload only after the room socket and Bark config are available. */
    internal fun pushLazy(
        json: () -> String,
        force: Boolean = false,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushWhenReady(json, force, onResult)

    private fun pushWhenReady(
        buildJson: () -> String,
        force: Boolean,
        onResult: ((sent: Boolean, status: Int) -> Unit)?,
    ): Boolean {
        val active = synchronized(lock) {
            if (!running || !connected) return false
            val current = socket ?: return false
            current to lifecycle
        }
        if (store.config == null) return false
        val device = store.barkDevice ?: return false
        val key = store.barkKey ?: return false
        val json = buildJson()
        val id = pushIds.incrementAndGet().toString()
        val sealed = BarkCrypto.seal(json, key)
        val frame = RelayPush.frame(id, device, sealed, force)
        return synchronized(lock) {
            if (!isCurrent(active.first, active.second) || !connected) return@synchronized false
            pendingPushes[id] = onResult
            val sent = active.first.send(frame)
            if (!sent) pendingPushes.remove(id)
            sent
        }
    }

    val hasBarkConfig: Boolean get() = store.barkDevice != null && store.barkKey != null
    val canPush: Boolean get() = connected && store.config != null && hasBarkConfig

    /** Registers for connection, peer and last-push state changes. */
    fun addListener(l: () -> Unit) { listeners.add(l) }

    private fun openSocket(config: RelayConfig, run: Long) {
        val request = Request.Builder()
            .url(config.wsUrl())
            .header("Authorization", "Bearer ${config.phoneSecret}")
            .build()
        synchronized(lock) {
            if (!running || lifecycle != run || socket != null || connecting) return
            connecting = true
            try {
                socket = http.newWebSocket(request, object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) = handleOpen(webSocket, run)
                    override fun onMessage(webSocket: WebSocket, text: String) = handleText(webSocket, run, config.room, text)
                    override fun onMessage(webSocket: WebSocket, bytes: okio.ByteString) =
                        handleBinary(webSocket, run, bytes.toByteArray())
                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        val responseCode = if (code == 1005 || code == 1006) 1000 else code
                        webSocket.close(responseCode, reason)
                    }
                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = handleSocketEnd(webSocket, run)
                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) =
                        handleSocketEnd(webSocket, run)
                })
            } finally {
                connecting = false
            }
        }
    }

    private fun handleOpen(webSocket: WebSocket, run: Long) {
        val changed = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            val changed = !connected || peerUp
            connected = true
            peerUp = false
            reconnectAttempt = 0
            changed
        }
        if (changed) notifyListeners()
    }

    private fun handleText(webSocket: WebSocket, run: Long, room: String, text: String) {
        if (!synchronized(lock) { isCurrent(webSocket, run) }) return
        val frame = try { JSONObject(text) } catch (_: Exception) { return }
        when (frame.optString("t")) {
            "peer" -> if (frame.has("up")) {
                if (frame.optBoolean("up")) handlePeerUp(webSocket, run, room) else handlePeerDown(webSocket, run)
            }
            "pushed" -> handlePushed(webSocket, run, frame)
        }
    }

    private fun handlePeerUp(webSocket: WebSocket, run: Long, room: String) {
        val old = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            transport.also { transport = null }
        }
        old?.peerGone()

        lateinit var replacement: RelayTransport
        replacement = RelayTransport(
            room = room,
            sendBytes = { bytes -> sendBinary(webSocket, run, bytes) },
            onLocalClose = { closeForReconnect(webSocket, run, replacement) },
        )
        val changed = synchronized(lock) {
            if (!isCurrent(webSocket, run)) null else {
                transport = replacement
                val changed = !peerUp
                peerUp = true
                changed
            }
        }
        if (changed == null) {
            replacement.peerGone()
            return
        }
        if (changed) notifyListeners()
        onTransport(replacement)
    }

    private fun handlePeerDown(webSocket: WebSocket, run: Long) {
        val result = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            val old = transport
            transport = null
            val changed = peerUp || old != null
            peerUp = false
            old to changed
        }
        result.first?.peerGone()
        if (result.second) notifyListeners()
    }

    private fun handleBinary(webSocket: WebSocket, run: Long, bytes: ByteArray) {
        val current = synchronized(lock) { if (isCurrent(webSocket, run)) transport else null }
        current?.deliver(bytes)
    }

    private fun sendBinary(webSocket: WebSocket, run: Long, bytes: ByteArray): Boolean = synchronized(lock) {
        if (!isCurrent(webSocket, run) || !connected) return@synchronized false
        webSocket.send(bytes.toByteString())
    }

    private fun handlePushed(webSocket: WebSocket, run: Long, frame: JSONObject) {
        val result = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            val id = frame.opt("id") as? String ?: return
            if (!PUSH_ID_PATTERN.matches(id) || !pendingPushes.containsKey(id)) return
            pendingPushes.remove(id)
        }
        val sent = frame.optBoolean("sent")
        val status = frame.optInt("status")
        val reason = frame.optString("reason", "")
        val time = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date())
        store.lastPush = when {
            sent -> "$time sent $status"
            reason == "foreground" -> "$time skipped (iPhone open)"
            reason == "network" -> "$time failed (Bark unreachable)"
            else -> "$time failed $status"
        }
        notifyListeners()
        result?.invoke(sent, status)
    }

    private fun handleSocketEnd(webSocket: WebSocket, run: Long) {
        var endedTransport: RelayTransport? = null
        var changed = false
        var retryDelay: Long? = null
        synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            socket = null
            pendingPushes.clear()
            endedTransport = transport
            transport = null
            changed = connected || peerUp
            connected = false
            peerUp = false
            if (running) {
                retryDelay = backoffMs(reconnectAttempt)
                reconnectAttempt++
            }
        }
        endedTransport?.peerGone()
        if (changed) notifyListeners()
        retryDelay?.let { scheduleReconnect(it, run) }
    }

    private fun closeForReconnect(webSocket: WebSocket, run: Long, closing: RelayTransport) {
        val changed = synchronized(lock) {
            if (!isCurrent(webSocket, run) || transport !== closing) return
            socket = null
            pendingPushes.clear()
            transport = null
            val changed = connected || peerUp
            connected = false
            peerUp = false
            changed
        }
        if (changed) notifyListeners()
        webSocket.close(1000, "relay transport closed")
        scheduleReconnect(0, run)
    }

    private fun scheduleReconnect(delayMs: Long, run: Long) {
        schedule(delayMs) {
            val retry = synchronized(lock) { running && lifecycle == run && socket == null && !connecting }
            if (retry) store.config?.let { openSocket(it, run) }
        }
    }

    private fun isCurrent(webSocket: WebSocket, run: Long): Boolean =
        running && lifecycle == run && socket === webSocket

    private fun notifyListeners() { listeners.forEach { it() } }

    companion object {
        private val PUSH_ID_PATTERN = Regex("^[A-Za-z0-9_-]{1,32}$")

        /** Exponential reconnect delay: 1, 2, 4 … seconds, capped at 60 seconds. */
        fun backoffMs(attempt: Int): Long = minOf(1_000L * (1L shl attempt.coerceIn(0, 6)), 60_000L)
    }
}
