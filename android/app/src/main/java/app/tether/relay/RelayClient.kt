package app.tether.relay

import android.os.SystemClock
import app.tether.link.LinkLog
import app.tether.link.Transport
import app.tether.report.ProblemLog
import java.util.LinkedHashMap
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
    private val log: (String) -> Unit = LinkLog::add,
    private val onSignal: (JSONObject) -> Unit = {},
    private val problemLog: ProblemLog? = null,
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
    private var sendBacklog = RelayAudioBacklog()

    /** Starts one authenticated socket when a room is configured. */
    fun start() {
        val config = store.config
        if (config == null) {
            logRelay("relay: start skipped (no room)")
            return
        }
        val run = synchronized(lock) {
            if (running) return@synchronized null
            running = true
            reconnectAttempt = 0
            ++lifecycle
        }
        if (run == null) {
            logRelay("relay: start skipped (already running)", config)
            return
        }
        logRelay("relay: start", config)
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

    /** Sends a signaling frame on the current authenticated relay socket. */
    fun sendSignal(frame: JSONObject): Boolean {
        val active = synchronized(lock) {
            if (!running || !connected) return false
            val current = socket ?: return false
            current to lifecycle
        }
        val text = frame.toString()
        return synchronized(lock) {
            if (!isCurrent(active.first, active.second) || !connected) return@synchronized false
            sendTextLocked(active.first, active.second, text)
        }
    }

    /** Sends an encrypted Bark push only when both the room socket and Bark credentials are available. */
    fun push(
        json: String,
        force: Boolean = false,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = push(json, force, nid = null, onResult = onResult)

    /** Sends an encrypted Bark push with an optional plaintext Bark notification id. */
    fun push(
        json: String,
        force: Boolean = false,
        nid: String?,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushEncryptedWhenReady({ json }, force, nid, onResult)

    /** Builds an expensive push payload only after the room socket and Bark config are available. */
    internal fun pushLazy(
        json: () -> String,
        force: Boolean = false,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushLazy(json, force, nid = null, onResult = onResult)

    /** Builds an encrypted push with an optional plaintext Bark notification id only when it can be sent. */
    internal fun pushLazy(
        json: () -> String,
        force: Boolean = false,
        nid: String?,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushEncryptedWhenReady(json, force, nid, onResult)

    /** Sends a Bark delete frame without encrypting an empty notification payload. */
    fun pushDelete(
        nid: String,
        onResult: ((sent: Boolean, status: Int) -> Unit)? = null,
    ): Boolean = pushFrameWhenReady(onResult) { id, device -> RelayPush.deleteFrame(id, device, nid) }

    private fun pushEncryptedWhenReady(
        buildJson: () -> String,
        force: Boolean,
        nid: String?,
        onResult: ((sent: Boolean, status: Int) -> Unit)?,
    ): Boolean = pushFrameWhenReady(onResult) { id, device ->
        val key = store.barkKey ?: return@pushFrameWhenReady null
        RelayPush.frame(id, device, BarkCrypto.seal(buildJson(), key), force, nid)
    }

    private fun pushFrameWhenReady(
        onResult: ((sent: Boolean, status: Int) -> Unit)?,
        buildFrame: (id: String, device: String) -> String?,
    ): Boolean {
        val active = synchronized(lock) {
            if (!running || !connected) return false
            val current = socket ?: return false
            current to lifecycle
        }
        if (store.config == null) return false
        val device = store.barkDevice ?: return false
        val id = pushIds.incrementAndGet().toString()
        val frame = buildFrame(id, device) ?: return false
        return synchronized(lock) {
            if (!isCurrent(active.first, active.second) || !connected) return@synchronized false
            pendingPushes[id] = onResult
            val sent = sendTextLocked(active.first, active.second, frame)
            if (!sent) pendingPushes.remove(id)
            sent
        }
    }

    val hasBarkConfig: Boolean get() = store.barkDevice != null && store.barkKey != null
    val canPush: Boolean get() = connected && store.config != null && hasBarkConfig

    /** Registers for connection, peer and last-push state changes. */
    fun addListener(l: () -> Unit) { listeners.add(l) }

    /** Stops delivering state changes to a screen that is no longer visible. */
    fun removeListener(l: () -> Unit) { listeners.remove(l) }

    /** Notifies listeners after an external writer changes relay-backed state such as Bark configuration. */
    internal fun notifyChanged() = notifyListeners()

    private fun openSocket(config: RelayConfig, run: Long) {
        val request = Request.Builder()
            .url(config.wsUrl())
            .header("Authorization", "Bearer ${config.phoneSecret}")
            .build()
        var retryDelay: Long? = null
        synchronized(lock) {
            if (!running || lifecycle != run || socket != null || connecting) {
                logRelay(
                    "relay: connect skipped (running=$running, current=${lifecycle == run}, socket=${socket != null}, connecting=$connecting)",
                    config,
                )
                return
            }
            connecting = true
            sendBacklog = RelayAudioBacklog()
            try {
                logRelay("relay: connecting", config)
                socket = RelayTls.client(http, config.certPin()).newWebSocket(request, object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) = handleOpen(webSocket, run, config)
                    override fun onMessage(webSocket: WebSocket, text: String) = handleText(webSocket, run, config.room, text)
                    override fun onMessage(webSocket: WebSocket, bytes: okio.ByteString) =
                        handleBinary(webSocket, run, config.room, bytes.toByteArray())
                    override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                        val responseCode = if (code == 1005 || code == 1006) 1000 else code
                        webSocket.close(responseCode, reason)
                    }
                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        logRelay("relay: closed $code $reason", config)
                        if (code != 1000 && synchronized(lock) { running }) problemLog?.record("warn", "relay.connect_failed", "relay WebSocket closed unexpectedly")
                        handleSocketEnd(webSocket, run)
                    }
                    override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                        logRelay(
                            "relay: failed ${t.javaClass.simpleName}: ${t.message} (HTTP ${response?.code ?: "-"})",
                            config,
                        )
                        val code = when {
                            response?.code == 401 -> "relay.auth"
                            t.message.orEmpty().contains("pong", ignoreCase = true) -> "relay.stall"
                            else -> "relay.connect_failed"
                        }
                        val message = if (response?.code != null) "relay WebSocket HTTP ${response.code}" else "relay WebSocket connection failed"
                        problemLog?.record("warn", code, message)
                        handleSocketEnd(webSocket, run)
                    }
                })
            } catch (e: Exception) {
                logRelay("relay: connect threw ${e.javaClass.simpleName}: ${e.message}", config)
                problemLog?.record("warn", "relay.connect_failed", "relay WebSocket connection failed")
                if (running && lifecycle == run) {
                    retryDelay = backoffMs(reconnectAttempt)
                    reconnectAttempt++
                }
            } finally {
                connecting = false
            }
        }
        retryDelay?.let { scheduleReconnect(it, run) }
    }

    private fun handleOpen(webSocket: WebSocket, run: Long, config: RelayConfig) {
        val changed = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            val changed = !connected || peerUp
            connected = true
            peerUp = false
            reconnectAttempt = 0
            changed
        }
        logRelay("relay: connected", config)
        if (changed) notifyListeners()
    }

    private fun handleText(webSocket: WebSocket, run: Long, room: String, text: String) {
        if (!synchronized(lock) { isCurrent(webSocket, run) }) return
        val frame = try { JSONObject(text) } catch (_: Exception) { return }
        if (frame.optString("t") == "sig") {
            onSignal(frame)
            return
        }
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

        val replacement = newTransport(webSocket, run, room)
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

    private fun handleBinary(webSocket: WebSocket, run: Long, room: String, bytes: ByteArray) {
        val (current, created) = synchronized(lock) {
            if (!isCurrent(webSocket, run)) return
            val existing = transport
            if (existing != null) {
                existing to false
            } else if (peerUp) {
                val replacement = newTransport(webSocket, run, room)
                transport = replacement
                replacement to true
            } else {
                return
            }
        }
        if (created) onTransport(current)
        current.deliver(bytes)
    }

    private fun newTransport(webSocket: WebSocket, run: Long, room: String): RelayTransport {
        val backlog = synchronized(lock) { sendBacklog }
        lateinit var replacement: RelayTransport
        replacement = RelayTransport(
            room = room,
            sendBytes = { bytes, audio -> sendBinary(webSocket, run, bytes, audio, backlog) },
            shouldDrop = { shouldDropAudio(webSocket, run, backlog) },
            onLocalClose = { closeForReconnect(webSocket, run, replacement) },
            droppedBacklog = { backlog.droppedAudioFrames },
        )
        return replacement
    }

    private fun sendTextLocked(webSocket: WebSocket, run: Long, text: String): Boolean {
        if (!isCurrent(webSocket, run) || !connected) return false
        val backlog = sendBacklog
        val now = SystemClock.elapsedRealtime()
        backlog.observe(webSocket.queueSize())
        if (!webSocket.send(text)) return false
        backlog.sent(text.toByteArray(Charsets.UTF_8).size, audio = false, atMillis = now)
        backlog.observe(webSocket.queueSize())
        return true
    }

    private fun shouldDropAudio(webSocket: WebSocket, run: Long, backlog: RelayAudioBacklog): Boolean = synchronized(lock) {
        if (!isCurrent(webSocket, run) || !connected) return@synchronized false
        backlog.shouldDropAudio(SystemClock.elapsedRealtime(), webSocket.queueSize())
    }

    private fun sendBinary(
        webSocket: WebSocket,
        run: Long,
        bytes: ByteArray,
        audio: Boolean,
        backlog: RelayAudioBacklog,
    ): RelayWriteResult = synchronized(lock) {
        if (!isCurrent(webSocket, run) || !connected) return@synchronized RelayWriteResult.FAILED
        val now = SystemClock.elapsedRealtime()
        backlog.observe(webSocket.queueSize())
        if (!webSocket.send(bytes.toByteString())) return@synchronized RelayWriteResult.FAILED
        backlog.sent(bytes.size, audio, now)
        backlog.observe(webSocket.queueSize())
        RelayWriteResult.SENT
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
        val reason = frame.optString("reason").takeIf { it.isNotEmpty() }
        if (!sent && reason != "foreground") problemLog?.record("warn", "push.failed", "Bark push not sent (HTTP $status)")
        store.lastPush = RelayPushResult(System.currentTimeMillis(), sent, status, reason)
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
        val reconnect = synchronized(lock) {
            if (!isCurrent(webSocket, run) || transport !== closing) return
            transport = null
            if (!closing.receivedAny) return@synchronized false
            socket = null
            pendingPushes.clear()
            connected = false
            peerUp = false
            true
        }
        if (!reconnect) return
        notifyListeners()
        webSocket.close(1000, "relay transport closed")
        scheduleReconnect(0, run)
    }

    private fun scheduleReconnect(delayMs: Long, run: Long) {
        logRelay("relay: reconnect in $delayMs ms")
        schedule(delayMs) {
            val retry = synchronized(lock) { running && lifecycle == run && socket == null && !connecting }
            if (retry) store.config?.let { openSocket(it, run) }
        }
    }

    private fun isCurrent(webSocket: WebSocket, run: Long): Boolean =
        running && lifecycle == run && socket === webSocket

    private fun notifyListeners() { listeners.forEach { it() } }

    private fun logRelay(event: String, config: RelayConfig? = store.config) {
        var safeEvent = URL_PATTERN.replace(event, "[url]")
        if (config != null) {
            if (config.room.isNotEmpty()) safeEvent = safeEvent.replace(config.room, "[redacted]")
            if (config.phoneSecret.isNotEmpty()) safeEvent = safeEvent.replace(config.phoneSecret, "[redacted]")
            if (config.clientSecret.isNotEmpty()) safeEvent = safeEvent.replace(config.clientSecret, "[redacted]")
        }
        log(safeEvent)
    }

    companion object {
        private val PUSH_ID_PATTERN = Regex("^[A-Za-z0-9_-]{1,32}$")
        private val URL_PATTERN = Regex("""(?i)\b(?:https?|wss?)://\S+""")

        /** Exponential reconnect delay: 1, 2, 4 … seconds, capped at 60 seconds. */
        fun backoffMs(attempt: Int): Long = minOf(1_000L * (1L shl attempt.coerceIn(0, 6)), 60_000L)
    }
}
