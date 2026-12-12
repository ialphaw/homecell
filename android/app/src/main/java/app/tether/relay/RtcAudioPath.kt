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
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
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
    private val connection: Connection,
    private val store: RelayPrefs,
    http: OkHttpClient,
    private val log: (String) -> Unit = LinkLog::add,
) {
    private val webRtc = WebRtcSupport(context, http)
    private val router = RtcAudioRouter(RtcHealth())
    private val keepaliveCadence = RtcKeepaliveCadence()
    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "tether-rtc-audio").apply { isDaemon = true }
    }
    private val rtcTx = AtomicLong()
    private val rtcRx = AtomicLong()
    private val semanticRejects = AtomicLong()
    @Volatile private var active: Session? = null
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
                "bye" -> active?.takeIf { it.id == message.b.optString("id") }?.let { closeSession(it, "bye") }
            }
        }
    }

    /** Call-scoped counters; the cached cipher itself remains bound to the link session. */
    fun resetStats() {
        rtcTx.set(0)
        rtcRx.set(0)
        semanticRejectsAtStart = semanticRejects.get()
        rejectedAtStart = cipherForStats?.rejected ?: 0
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
        )
    }

    /** Stops the active attempt immediately; terminal close also releases its executor after cleanup. */
    fun close(reason: String, terminal: Boolean = false) {
        if (connection.audioSidePath === sendHook) connection.audioSidePath = null
        if (terminal) this.terminal = true
        executor.execute {
            active?.let { closeSession(it, reason) }
            if (terminal) executor.shutdown()
        }
    }

    private fun startOffer(body: JSONObject) {
        val id = body.optString("id")
        val sdp = body.optString("sdp")
        if (!RtcSignal.isValidId(id) || sdp.isBlank()) return

        active?.let { closeSession(it, "replaced") }
        val cipher = connection.rtcAudioCipher() ?: return
        cipherForStats = cipher
        val session = Session(id, cipher)
        active = session
        connection.audioSidePath = sendHook
        log("rtc: offer id=$id")

        try {
            val config = store.config ?: throw IOException("relay room is not configured")
            val iceServers = try {
                webRtc.fetchIceServers(config, timeoutSeconds = 3)
            } catch (_: Exception) {
                log("rtc: TURN unavailable; using STUN")
                webRtc.stunOnly()
            }
            val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
                iceTransportsType = PeerConnection.IceTransportsType.ALL
            }
            val peerConnection = webRtc.createPeerConnection(rtcConfig, peerObserver(session))
                ?: throw IOException("peer connection creation failed")
            session.peerConnection = peerConnection
            peerConnection.setRemoteDescription(object : SdpObserver {
                override fun onCreateSuccess(description: SessionDescription) = Unit
                override fun onCreateFailure(error: String) = Unit
                override fun onSetSuccess() {
                    executor.execute {
                        if (!isActive(session)) return@execute
                        session.remoteDescriptionSet = true
                        session.pendingRemoteCandidates.forEach { session.peerConnection?.addIceCandidate(it) }
                        session.pendingRemoteCandidates.clear()
                        createAnswer(session)
                    }
                }
                override fun onSetFailure(error: String) {
                    executor.execute { closeSession(session, "remote description failed") }
                }
            }, SessionDescription(SessionDescription.Type.OFFER, sdp))
        } catch (_: Exception) {
            closeSession(session, "setup failed")
        }
    }

    private fun createAnswer(session: Session) {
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
                            }
                        }
                        override fun onSetFailure(error: String) {
                            executor.execute { closeSession(session, "local description failed") }
                        }
                    }, description)
                }
            }
            override fun onSetSuccess() = Unit
            override fun onCreateFailure(error: String) {
                executor.execute { closeSession(session, "answer creation failed") }
            }
            override fun onSetFailure(error: String) {
                executor.execute { closeSession(session, "answer creation failed") }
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
            if (state == PeerConnection.IceConnectionState.FAILED || state == PeerConnection.IceConnectionState.CLOSED) {
                executor.execute { closeSession(session, "ICE ${state.name.lowercase()}") }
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
                    connection.deliverSideAudio(it)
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
                    session.receiver?.receive(bytes, SystemClock.elapsedRealtime())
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
                    scheduleKeepalives(session)
                    pollRouteStats(session)
                }
            }
            DataChannel.State.CLOSING, DataChannel.State.CLOSED -> closeSession(session, "data channel closed")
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
        return router.send(now) {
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

    private fun closeSession(session: Session, reason: String) {
        if (!isActive(session)) return
        active = null
        router.channelClosed(SystemClock.elapsedRealtime())
        session.keepalive?.cancel(false)
        session.statsPoll?.cancel(false)
        synchronized(session.sendLock) {
            session.disposed = true
            session.dataChannel?.let(webRtc::disposeDataChannel)
            session.dataChannel = null
        }
        session.peerConnection?.let(webRtc::disposePeerConnection)
        session.peerConnection = null
        session.receiver = null
        if (connection.audioSidePath === sendHook) connection.audioSidePath = null
        log("rtc: closed id=${session.id} reason=$reason")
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
        val pendingRemoteCandidates = ArrayList<IceCandidate>()
        var remoteDescriptionSet = false
        var channelOpened = false
        var route = "unknown"
        var routeReported = false
    }

    private companion object {
        private const val DATA_CHANNEL = "audio"
        private const val KEEPALIVE_MS = 250L
        private const val STATS_POLL_MS = 500L
    }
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
)

/** Selects exactly one audio route per frame and counts actual relay↔RTC transitions. */
internal class RtcAudioRouter(private val health: RtcHealth) {
    private val healthLock = Any()
    private val routeLock = Any()
    private var lastRtc: Boolean? = null
    private var switchCount = 0L

    val switches: Long get() = synchronized(routeLock) { switchCount }

    fun channelOpened(at: Long) = synchronized(healthLock) { health.channelOpened(at) }
    fun channelClosed(at: Long) = synchronized(healthLock) { health.channelClosed(at) }
    fun received(at: Long) = synchronized(healthLock) { health.received(at) }
    fun isHealthy(at: Long): Boolean = synchronized(healthLock) { health.isHealthy(at) }

    fun send(at: Long, tryRtc: () -> Boolean): Boolean {
        val rtc = isHealthy(at) && tryRtc()
        synchronized(routeLock) {
            if (lastRtc != null && lastRtc != rtc) switchCount++
            lastRtc = rtc
        }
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
