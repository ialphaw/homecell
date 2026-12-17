package app.tether.relay

import android.content.Context
import android.os.SystemClock
import app.tether.core.AudioFrame
import app.tether.core.Message
import app.tether.core.RtcAudioCipher
import app.tether.core.RtcAudioException
import app.tether.core.RtcHealth
import app.tether.core.RtcPacketType
import app.tether.core.RtcSignal
import app.tether.core.T
import app.tether.link.Connection
import app.tether.link.LinkLog
import app.tether.report.ProblemLog
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import okhttp3.OkHttpClient
import org.json.JSONObject
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.PeerConnection
import org.webrtc.RTCStatsCollectorCallback
import org.webrtc.RTCStatsReport
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription

/** Owns the phone-side PeerConnection that carries authenticated call audio beside the relay link. */
internal class RtcAudioPath(
    context: Context,
    connection: Connection,
    private val store: RelayPrefs,
    http: OkHttpClient,
    private val log: (String) -> Unit = LinkLog::add,
    /** Read at each setup: when true and TURN credentials arrived, only relayed candidates are used. */
    private val forceTurn: () -> Boolean = { false },
    private val problemLog: ProblemLog? = null,
) {
    @Volatile private var connection = connection
    @Volatile private var parked = false
    private val survivedCurrentDrop = AtomicBoolean(false)
    private val rtcSurvivedRelayDrops = AtomicLong()
    private val webRtc = WebRtcSupport(context, http)
    private val router = RtcAudioRouter(RtcHealth()) {
        problemLog?.record("warn", "call.audio_fallback", "WebRTC audio fell back to relay")
    }
    private val keepaliveCadence = RtcKeepaliveCadence()
    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "tether-rtc-audio").apply { isDaemon = true }
    }
    private val rtcTx = AtomicLong()
    private val rtcRx = AtomicLong()
    private val semanticRejects = AtomicLong()
    private val rtcRestarts = AtomicLong()
    private val rtcReconnects = AtomicLong()
    private val reconnectTracker = RtcReconnectTracker()
    @Volatile private var active: Session? = null
    @Volatile private var lastRoute = "unknown"
    @Volatile private var cipherForStats: RtcAudioCipher? = null
    @Volatile private var rejectedAtStart = 0
    @Volatile private var semanticRejectsAtStart = 0L
    @Volatile private var terminal = false
    private val sendHook: (ByteArray) -> Boolean = ::trySendAudio

    /** Control messages arrive on the link reader; all signaling/native operations stay on this executor. */
    fun onSignal(message: Message) {
        if (terminal || connection.transport.label != "relay") return
        executor.execute {
            when (message.b.optString("k")) {
                "offer" -> startOffer(message.b)
                "cand" -> addRemoteCandidate(message.b)
                "bye" -> active?.takeIf { it.id == message.b.optString("id") }?.let {
                    closeSession(it, "bye", failed = true, notifyPeer = false)
                }
            }
        }
    }

    /** Call-scoped counters; the cached cipher itself remains bound to the link session. */
    fun resetStats() {
        rtcTx.set(0)
        rtcRx.set(0)
        semanticRejectsAtStart = semanticRejects.get()
        rejectedAtStart = cipherForStats?.rejected ?: 0
        rtcRestarts.set(0)
        rtcReconnects.set(0)
        rtcSurvivedRelayDrops.set(0)
        survivedCurrentDrop.set(false)
        reconnectTracker.reset()
        lastRoute = active?.route ?: "unknown"
        router.reset(SystemClock.elapsedRealtime())
    }

    fun stats(): RtcAudioPathStats {
        val cipher = cipherForStats
        val rejected = maxOf(0, (cipher?.rejected ?: 0) - rejectedAtStart) +
            maxOf(0L, semanticRejects.get() - semanticRejectsAtStart)
        return RtcAudioPathStats(
            path = if (router.isHealthy(SystemClock.elapsedRealtime())) "webrtc" else "relay",
            tx = rtcTx.get(),
            rx = rtcRx.get(),
            switches = router.switches,
            rejected = rejected,
            restarts = rtcRestarts.get(),
            reconnects = rtcReconnects.get(),
            survivedRelayDrops = rtcSurvivedRelayDrops.get(),
            route = active?.route ?: lastRoute,
        )
    }

    /** Whether the current data channel remains open. */
    fun hasOpenDataChannel(): Boolean {
        val session = active ?: return false
        val channel = session.dataChannel ?: return false
        return !session.disposed && runCatching { channel.state() == DataChannel.State.OPEN }.getOrDefault(false)
    }

    /** Whether the current data channel is open and still receiving authenticated keepalives or audio. */
    fun hasHealthyDataChannel(): Boolean =
        hasOpenDataChannel() && router.isHealthy(SystemClock.elapsedRealtime())

    internal fun attachedConnection(): Connection = connection
    internal fun isTerminal(): Boolean = terminal

    /** Retain the live peer connection during the bridge's relay-reconnect grace. */
    fun park() {
        if (terminal) return
        parked = true
        survivedCurrentDrop.set(false)
    }

    /** Point future signalling and audio delivery at a replacement link without changing the RTC session. */
    fun reattach(newConnection: Connection): Boolean {
        val oldConnection = connection
        val newPeerKey = newConnection.peerKey
        val samePeer = newPeerKey != null && oldConnection.peerKey?.contentEquals(newPeerKey) == true
        if (terminal || rtcLinkBackDisposition(samePeer, hasHealthyDataChannel()) != RtcLinkBackDisposition.REATTACH) return false
        connection = newConnection
        newConnection.audioSidePath = sendHook
        return true
    }

    /** Finish a link handover after AudioSession has moved its target. */
    fun finishReattach(oldConnection: Connection): Boolean {
        if (terminal) return false
        if (oldConnection.audioSidePath === sendHook) oldConnection.audioSidePath = null
        parked = false
        return true
    }

    /** RTC-only downlink for the interval where the relay Connection is closed. */
    fun sendWhileParked(frame: ByteArray): Boolean = parked && !terminal && trySendAudio(frame)

    private fun noteAudioWhileParked() {
        if (parked && survivedCurrentDrop.compareAndSet(false, true)) rtcSurvivedRelayDrops.incrementAndGet()
    }

    /** Stops the active attempt immediately; terminal close also releases its executor after cleanup. */
    fun close(reason: String, terminal: Boolean = false) {
        if (this.terminal) return
        if (connection.audioSidePath === sendHook) connection.audioSidePath = null
        if (terminal) this.terminal = true
        executor.execute {
            active?.let { closeSession(it, reason, failed = false) }
            if (terminal) executor.shutdown()
        }
    }

    private fun startOffer(body: JSONObject) {
        val id = body.optString("id")
        val sdp = body.optString("sdp")
        if (!RtcSignal.isValidId(id) || sdp.isBlank()) return

        val current = active
        when (rtcOfferDisposition(current?.id, id)) {
            RtcOfferDisposition.ICE_RESTART -> {
                applyRemoteOffer(current!!, sdp, iceRestart = true)
                return
            }
            RtcOfferDisposition.NEW_ATTEMPT -> Unit
        }

        current?.let { closeSession(it, "replaced", failed = true, notifyPeer = false) }
        if (reconnectTracker.startedAfterFailure()) rtcReconnects.incrementAndGet()
        val cipher = connection.rtcAudioCipher() ?: return
        cipherForStats = cipher
        val session = Session(id, cipher)
        active = session
        connection.audioSidePath = sendHook
        session.setupTimeout = executor.schedule({
            if (isActive(session) && !session.setupComplete) {
                closeSession(session, "setup not healthy within ${SETUP_TIMEOUT_MS}ms", failed = true)
            }
        }, SETUP_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        log("rtc: offer id=$id")

        try {
            val config = store.config ?: throw IOException("relay room is not configured")
            var turnAvailable = true
            val iceServers = try {
                webRtc.fetchIceServers(config, timeoutSeconds = 3)
            } catch (_: Exception) {
                problemLog?.record("warn", "turn.fetch_failed", "TURN credentials unavailable; using STUN")
                log("rtc: TURN unavailable; using STUN")
                turnAvailable = false
                webRtc.stunOnly()
            }
            // Relay-only without TURN servers would leave no candidates at all, so the override needs TURN.
            val turnOnly = turnAvailable && forceTurn()
            if (turnOnly) log("rtc: TURN only (forced)")
            val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
                iceTransportsType = if (turnOnly) {
                    PeerConnection.IceTransportsType.RELAY
                } else {
                    PeerConnection.IceTransportsType.ALL
                }
            }
            val peerConnection = webRtc.createPeerConnection(rtcConfig, peerObserver(session))
                ?: throw IOException("peer connection creation failed")
            session.peerConnection = peerConnection
            applyRemoteOffer(session, sdp, iceRestart = false)
        } catch (_: Exception) {
            closeSession(session, "setup failed", failed = true)
        }
    }

    private fun applyRemoteOffer(session: Session, sdp: String, iceRestart: Boolean) {
        if (!isActive(session) || session.remoteOfferPending) return
        val peerConnection = session.peerConnection ?: return
        session.remoteOfferPending = true
        session.remoteDescriptionSet = false
        if (iceRestart) session.pendingRemoteCandidates.clear()
        try {
            peerConnection.setRemoteDescription(object : SdpObserver {
                override fun onCreateSuccess(description: SessionDescription) = Unit
                override fun onCreateFailure(error: String) = Unit
                override fun onSetSuccess() {
                    executor.execute {
                        if (!isActive(session)) return@execute
                        session.remoteOfferPending = false
                        session.remoteDescriptionSet = true
                        session.pendingRemoteCandidates.forEach { session.peerConnection?.addIceCandidate(it) }
                        session.pendingRemoteCandidates.clear()
                        createAnswer(session, countIceRestart = iceRestart)
                    }
                }
                override fun onSetFailure(error: String) {
                    executor.execute {
                        session.remoteOfferPending = false
                        closeSession(session, "remote description failed", failed = true)
                    }
                }
            }, SessionDescription(SessionDescription.Type.OFFER, sdp))
        } catch (_: Exception) {
            session.remoteOfferPending = false
            closeSession(session, "remote description failed", failed = true)
        }
    }

    private fun createAnswer(session: Session, countIceRestart: Boolean) {
        val peerConnection = session.peerConnection ?: return
        peerConnection.createAnswer(object : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) {
                executor.execute {
                    if (!isActive(session)) return@execute
                    val current = session.peerConnection ?: return@execute
                    current.setLocalDescription(object : SdpObserver {
                        override fun onCreateSuccess(description: SessionDescription) = Unit
                        override fun onCreateFailure(error: String) = Unit
                        override fun onSetSuccess() {
                            executor.execute {
                                if (!isActive(session)) return@execute
                                val localSdp = session.peerConnection?.localDescription?.description ?: description.description
                                connection.sendUrgent(Message(T.RTC, signal("answer", session.id).put("sdp", localSdp)))
                                if (countIceRestart) rtcRestarts.incrementAndGet()
                            }
                        }
                        override fun onSetFailure(error: String) {
                            executor.execute { closeSession(session, "local description failed", failed = true) }
                        }
                    }, description)
                }
            }
            override fun onSetSuccess() = Unit
            override fun onCreateFailure(error: String) {
                executor.execute { closeSession(session, "answer creation failed", failed = true) }
            }
            override fun onSetFailure(error: String) {
                executor.execute { closeSession(session, "answer creation failed", failed = true) }
            }
        }, MediaConstraints())
    }

    private fun peerObserver(session: Session): PeerConnection.Observer = webRtc.peerObserver(
        onIceCandidate = { candidate ->
            executor.execute {
                if (!isActive(session)) return@execute
                connection.sendUrgent(Message(T.RTC, signal("cand", session.id).put("c", webRtc.candidateJson(candidate))))
            }
        },
        onDataChannel = { channel -> executor.execute { attachDataChannel(session, channel) } },
        onIceConnectionState = { state ->
            executor.execute {
                if (!isActive(session)) return@execute
                when (state) {
                    PeerConnection.IceConnectionState.DISCONNECTED,
                    PeerConnection.IceConnectionState.FAILED -> {
                        if (!session.iceDisconnected) {
                            session.iceDisconnected = true
                            session.iceFailureState = state.name.lowercase()
                            session.iceDisconnectGrace.disconnected(SystemClock.elapsedRealtime())
                            session.iceDisconnectTimeout = executor.schedule({
                                val now = SystemClock.elapsedRealtime()
                                if (isActive(session) && session.iceDisconnected && session.iceDisconnectGrace.shouldFail(now)) {
                                    closeSession(session, "ICE ${session.iceFailureState} for ${ICE_RESTART_WAIT_MS}ms", failed = true)
                                }
                            }, ICE_RESTART_WAIT_MS, TimeUnit.MILLISECONDS)
                        }
                    }
                    PeerConnection.IceConnectionState.CONNECTED,
                    PeerConnection.IceConnectionState.COMPLETED -> {
                        session.iceDisconnected = false
                        session.iceDisconnectGrace.reconnected()
                        session.iceDisconnectTimeout?.cancel(false)
                        session.iceDisconnectTimeout = null
                    }
                    PeerConnection.IceConnectionState.CLOSED ->
                        closeSession(session, "ICE ${state.name.lowercase()}", failed = true)
                    else -> Unit
                }
            }
        },
    )

    private fun attachDataChannel(session: Session, channel: DataChannel) {
        if (!isActive(session) || channel.label() != DATA_CHANNEL) {
            webRtc.disposeDataChannel(channel)
            return
        }
        val attached = synchronized(session.sendLock) {
            if (session.disposed) {
                false
            } else {
                session.dataChannel?.let(webRtc::disposeDataChannel)
                session.dataChannel = channel
                session.receiver = RtcAudioPacketReceiver(session.cipher, router, onRejectedPacket = { semanticRejects.incrementAndGet() }) {
                    rtcRx.incrementAndGet()
                    noteAudioWhileParked()
                    connection.deliverSideAudio(it, allowClosed = parked)
                }
                true
            }
        }
        if (!attached) {
            webRtc.disposeDataChannel(channel)
            return
        }
        channel.registerObserver(object : DataChannel.Observer {
            override fun onBufferedAmountChange(previousAmount: Long) = Unit
            override fun onStateChange() {
                executor.execute { onDataChannelState(session, channel) }
            }
            override fun onMessage(buffer: DataChannel.Buffer) {
                if (!buffer.binary) return
                val source = buffer.data.slice()
                val bytes = ByteArray(source.remaining())
                source.get(bytes)
                executor.execute {
                    if (!isActive(session) || session.dataChannel !== channel) return@execute
                    val now = SystemClock.elapsedRealtime()
                    if (session.receiver?.receive(bytes, now) == true) {
                        session.lastReceivedAt = now
                        if (!session.setupComplete && router.isHealthy(now)) {
                            session.setupComplete = true
                            session.setupTimeout?.cancel(false)
                            session.setupTimeout = null
                        }
                    }
                }
            }
        })
        onDataChannelState(session, channel)
    }

    private fun onDataChannelState(session: Session, channel: DataChannel) {
        if (!isActive(session) || session.dataChannel !== channel) return
        when (channel.state()) {
            DataChannel.State.OPEN -> {
                if (!session.channelOpened) {
                    session.channelOpened = true
                    val now = SystemClock.elapsedRealtime()
                    router.channelOpened(now)
                    keepaliveCadence.reset()
                    log("rtc: open route=${session.route}")
                    session.healthWatchdog = executor.scheduleAtFixedRate({
                        if (!isActive(session) || session.iceDisconnected || session.lastReceivedAt == null) return@scheduleAtFixedRate
                        val now = SystemClock.elapsedRealtime()
                        if (router.unhealthyFor(now)?.let { it >= UNHEALTHY_TEARDOWN_MS } == true) {
                            closeSession(session, "RTC unhealthy for ${UNHEALTHY_TEARDOWN_MS}ms", failed = true)
                        }
                    }, KEEPALIVE_MS, KEEPALIVE_MS, TimeUnit.MILLISECONDS)
                    scheduleKeepalives(session)
                    pollRouteStats(session)
                }
            }
            DataChannel.State.CLOSING, DataChannel.State.CLOSED ->
                closeSession(session, "data channel closed", failed = true)
            else -> Unit
        }
    }

    private fun scheduleKeepalives(session: Session) {
        session.keepalive?.cancel(false)
        session.keepalive = executor.scheduleAtFixedRate({
            if (!isActive(session)) return@scheduleAtFixedRate
            val now = SystemClock.elapsedRealtime()
            if (!keepaliveCadence.due(now)) return@scheduleAtFixedRate
            synchronized(session.sendLock) {
                guardedRtcSend(session.disposed) {
                    val channel = session.dataChannel
                    if (channel == null || channel.state() != DataChannel.State.OPEN) {
                        false
                    } else {
                        val packet = session.cipher.seal(RtcPacketType.KEEPALIVE, ByteArray(0))
                        channel.send(DataChannel.Buffer(ByteBuffer.wrap(packet), true))
                    }
                }
            }
        }, 0, KEEPALIVE_MS, TimeUnit.MILLISECONDS)
    }

    private fun trySendAudio(frame: ByteArray): Boolean {
        val session = active ?: return false
        val now = SystemClock.elapsedRealtime()
        val sent = router.send(now) {
            synchronized(session.sendLock) {
                guardedRtcSend(session.disposed) {
                    val channel = session.dataChannel
                    if (channel == null || channel.state() != DataChannel.State.OPEN) {
                        false
                    } else {
                        val packet = session.cipher.seal(RtcPacketType.AUDIO, frame)
                        val sent = channel.send(DataChannel.Buffer(ByteBuffer.wrap(packet), true))
                        if (sent) rtcTx.incrementAndGet()
                        sent
                    }
                }
            }
        }
        if (sent) noteAudioWhileParked()
        return sent
    }

    private fun addRemoteCandidate(body: JSONObject) {
        val session = active?.takeIf { it.id == body.optString("id") } ?: return
        val candidate = webRtc.remoteCandidate(body, session.id) ?: return
        if (session.remoteDescriptionSet) {
            session.peerConnection?.addIceCandidate(candidate)
        } else {
            session.pendingRemoteCandidates += candidate
        }
    }

    private fun pollRouteStats(session: Session) {
        if (!isActive(session) || session.routeReported) return
        val peerConnection = session.peerConnection ?: return
        try {
            peerConnection.getStats(object : RTCStatsCollectorCallback {
                override fun onStatsDelivered(report: RTCStatsReport) {
                    executor.execute {
                        if (!isActive(session) || session.routeReported) return@execute
                        val route = webRtc.routeFrom(report)
                        if (route == null) {
                            scheduleStatsPoll(session)
                        } else {
                            session.route = route
                            lastRoute = route
                            session.routeReported = true
                            session.statsPoll?.cancel(false)
                            session.statsPoll = null
                            log("rtc: route=$route")
                        }
                    }
                }
            })
        } catch (_: Exception) {
            scheduleStatsPoll(session)
        }
    }

    private fun scheduleStatsPoll(session: Session) {
        if (!isActive(session) || session.statsPoll != null) return
        session.statsPoll = executor.schedule({
            session.statsPoll = null
            pollRouteStats(session)
        }, STATS_POLL_MS, TimeUnit.MILLISECONDS)
    }

    /**
     * Tears [session] down. A failure this phone detected itself is reported to the iPhone with a bye, so it
     * starts its next attempt at once instead of waiting until its own watchdog notices the dead channel.
     */
    private fun closeSession(session: Session, reason: String, failed: Boolean, notifyPeer: Boolean = failed) {
        if (!isActive(session)) return
        active = null
        val failedWhileParked = parked && failed
        if (notifyPeer) connection.sendUrgent(Message(T.RTC, signal("bye", session.id)))
        if (failed) reconnectTracker.attemptFailed()
        router.channelClosed(SystemClock.elapsedRealtime())
        session.keepalive?.cancel(false)
        session.statsPoll?.cancel(false)
        session.setupTimeout?.cancel(false)
        session.healthWatchdog?.cancel(false)
        session.iceDisconnectTimeout?.cancel(false)
        synchronized(session.sendLock) {
            session.disposed = true
            session.dataChannel?.let(webRtc::disposeDataChannel)
            session.dataChannel = null
        }
        session.peerConnection?.let(webRtc::disposePeerConnection)
        session.peerConnection = null
        session.receiver = null
        if (connection.audioSidePath === sendHook) connection.audioSidePath = null
        lastRoute = session.route
        log("rtc: closed id=${session.id} reason=$reason")
        if (failedWhileParked) {
            terminal = true
            parked = false
            executor.shutdown()
        }
    }

    private fun isActive(session: Session): Boolean = active === session

    private fun signal(kind: String, id: String): JSONObject = JSONObject()
        .put("k", kind)
        .put("id", id)

    private class Session(val id: String, val cipher: RtcAudioCipher) {
        val sendLock = Any()
        var disposed = false
        var peerConnection: PeerConnection? = null
        @Volatile var dataChannel: DataChannel? = null
        var receiver: RtcAudioPacketReceiver? = null
        var keepalive: ScheduledFuture<*>? = null
        var statsPoll: ScheduledFuture<*>? = null
        var setupTimeout: ScheduledFuture<*>? = null
        var healthWatchdog: ScheduledFuture<*>? = null
        var iceDisconnectTimeout: ScheduledFuture<*>? = null
        val iceDisconnectGrace = RtcIceDisconnectGrace()
        var iceFailureState = "disconnected"
        val pendingRemoteCandidates = ArrayList<IceCandidate>()
        @Volatile var lastReceivedAt: Long? = null
        var remoteDescriptionSet = false
        var remoteOfferPending = false
        var setupComplete = false
        var iceDisconnected = false
        var channelOpened = false
        var route = "unknown"
        var routeReported = false
    }

    private companion object {
        private const val DATA_CHANNEL = "audio"
        private const val KEEPALIVE_MS = 250L
        private const val STATS_POLL_MS = 500L
        private const val SETUP_TIMEOUT_MS = 6_000L
        private const val UNHEALTHY_TEARDOWN_MS = 1_500L
        private const val ICE_RESTART_WAIT_MS = 2_000L
    }
}

internal enum class RtcLinkDropDisposition { PARK, CLOSE }

internal fun rtcLinkDropDisposition(bridgedCall: Boolean, dataChannelOpen: Boolean): RtcLinkDropDisposition =
    if (bridgedCall && dataChannelOpen) RtcLinkDropDisposition.PARK else RtcLinkDropDisposition.CLOSE

internal enum class RtcLinkBackDisposition { REATTACH, REOFFER }

internal fun rtcLinkBackDisposition(samePeerKey: Boolean, channelHealthy: Boolean): RtcLinkBackDisposition =
    if (samePeerKey && channelHealthy) RtcLinkBackDisposition.REATTACH else RtcLinkBackDisposition.REOFFER

internal enum class RtcOfferDisposition { NEW_ATTEMPT, ICE_RESTART }

internal class RtcReconnectTracker {
    private val failedAttemptPending = AtomicBoolean()

    fun reset() {
        failedAttemptPending.set(false)
    }

    fun attemptFailed() {
        failedAttemptPending.set(true)
    }

    fun startedAfterFailure(): Boolean = failedAttemptPending.getAndSet(false)
}

internal fun rtcOfferDisposition(activeAttemptId: String?, incomingAttemptId: String): RtcOfferDisposition =
    if (activeAttemptId != null && activeAttemptId == incomingAttemptId) {
        RtcOfferDisposition.ICE_RESTART
    } else {
        RtcOfferDisposition.NEW_ATTEMPT
    }
internal class RtcIceDisconnectGrace(private val timeoutMs: Long = 2_000L) {
    private var disconnectedAt: Long? = null

    fun disconnected(at: Long) {
        if (disconnectedAt == null) disconnectedAt = at
    }

    fun reconnected() {
        disconnectedAt = null
    }

    fun shouldFail(at: Long): Boolean =
        disconnectedAt?.let { at >= it && at - it >= timeoutMs } == true
}


internal fun guardedRtcSend(closed: Boolean, send: () -> Boolean): Boolean {
    if (closed) return false
    return try {
        send()
    } catch (_: Throwable) {
        false
    }
}

internal data class RtcAudioPathStats(
    val path: String,
    val tx: Long,
    val rx: Long,
    val switches: Long,
    val rejected: Long,
    val restarts: Long,
    val reconnects: Long,
    val survivedRelayDrops: Long,
    val route: String,
)

/** Counts relay↔RTC path changes based on whether this frame's RTC copy was actually sent. */
internal class RtcAudioRouter(private val health: RtcHealth, private val onFallback: () -> Unit = {}) {
    private val healthLock = Any()
    private val routeLock = Any()
    private var lastRtc: Boolean? = null
    private var switchCount = 0L

    val switches: Long get() = synchronized(routeLock) { switchCount }

    fun channelOpened(at: Long) = synchronized(healthLock) { health.channelOpened(at) }
    fun channelClosed(at: Long) = synchronized(healthLock) { health.channelClosed(at) }
    fun received(at: Long) = synchronized(healthLock) { health.received(at) }
    fun isHealthy(at: Long): Boolean = synchronized(healthLock) { health.isHealthy(at) }
    fun unhealthyFor(at: Long): Long? = synchronized(healthLock) { health.unhealthyFor(at) }

    fun send(at: Long, tryRtc: () -> Boolean): Boolean {
        val rtc = tryRtc()
        val fellBack = synchronized(routeLock) {
            val fellBack = lastRtc == true && !rtc
            if (lastRtc != null && lastRtc != rtc) switchCount++
            lastRtc = rtc
            fellBack
        }
        if (fellBack) onFallback()
        return rtc
    }

    fun reset(at: Long) {
        synchronized(healthLock) { health.channelClosed(at) }
        synchronized(routeLock) {
            lastRtc = null
            switchCount = 0
        }
    }
}

/** Pure packet ingress: invalid ciphertext or invalid audio payload is dropped and counted. */
internal class RtcAudioPacketReceiver(
    private val cipher: RtcAudioCipher,
    private val router: RtcAudioRouter,
    private val onRejectedPacket: () -> Unit = {},
    private val onAudio: (ByteArray) -> Unit,
) {
    private val localRejects = AtomicLong()
    val rejected: Long get() = cipher.rejected.toLong() + localRejects.get()

    fun receive(packet: ByteArray, at: Long): Boolean {
        val (type, plaintext) = try {
            cipher.open(packet)
        } catch (_: RtcAudioException) {
            return false
        }
        when (type) {
            RtcPacketType.AUDIO -> {
                if (AudioFrame.parse(plaintext) == null) return reject()
                router.received(at)
                onAudio(plaintext)
            }
            RtcPacketType.KEEPALIVE -> {
                if (plaintext.isNotEmpty()) return reject()
                router.received(at)
            }
        }
        return true
    }

    private fun reject(): Boolean {
        localRejects.incrementAndGet()
        onRejectedPacket()
        return false
    }
}

/** Allows scheduled 250 ms keepalive ticks despite small executor delays. */
internal class RtcKeepaliveCadence {
    private var lastSentAt: Long? = null

    @Synchronized fun due(at: Long): Boolean {
        val last = lastSentAt
        if (last != null && (at < last || at - last < 200L)) return false
        lastSentAt = at
        return true
    }

    @Synchronized fun reset() {
        lastSentAt = null
    }
}
