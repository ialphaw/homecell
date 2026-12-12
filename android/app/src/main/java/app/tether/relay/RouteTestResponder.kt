package app.tether.relay

import android.content.Context
import app.tether.link.LinkLog
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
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
import java.util.concurrent.Executors

/** Automatically answers the phone side of the experimental route test. */
class RouteTestResponder(
    context: Context,
    private val store: RelayPrefs,
    private val http: OkHttpClient,
    private val sendSignal: (JSONObject) -> Boolean,
    private val log: (String) -> Unit = LinkLog::add,
) {
    private val webRtc = WebRtcSupport(context, http)
    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "tether-route-test").apply { isDaemon = true }
    }

    /** Called by RelayClient for signaling frames; all state and WebRTC work is serialized off the UI thread. */
    fun onSignal(frame: JSONObject) {
        executor.execute {
            when (frame.optString("k")) {
                "echo" -> echoResponse(frame)?.let(sendSignal)
                "offer" -> startOffer(frame)
                "cand" -> addRemoteCandidate(frame)
                "bye" -> active?.takeIf { it.id == frame.optString("id") }?.let(::closeSession)
            }
        }
    }

    /** Ends the active peer connection when the authenticated relay socket goes away. */
    fun onRelayDisconnected() {
        executor.execute { active?.let(::closeSession) }
    }

    private var active: Session? = null

    private fun startOffer(frame: JSONObject) {
        val id = frame.optString("id")
        val sdp = frame.optString("sdp")
        if (!TEST_ID.matches(id) || sdp.isBlank()) return

        active?.let(::closeSession)
        val session = Session(id, frame.optBoolean("relayOnly"))
        active = session
        session.timeout = executor.schedule({ closeSession(session) }, SESSION_TIMEOUT_SECONDS, TimeUnit.SECONDS)

        try {
            val config = store.config ?: throw IOException("relay room is not configured")
            val iceServers = webRtc.fetchIceServers(config)
            val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
                iceTransportsType = if (session.relayOnly) {
                    PeerConnection.IceTransportsType.RELAY
                } else {
                    PeerConnection.IceTransportsType.ALL
                }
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
                    executor.execute { closeSession(session) }
                }
            }, SessionDescription(SessionDescription.Type.OFFER, sdp))
        } catch (_: Exception) {
            closeSession(session)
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
                                sendSignal(signal("answer", session.id).put("sdp", localSdp))
                                pollRouteStats(session)
                            }
                        }
                        override fun onSetFailure(error: String) {
                            executor.execute { closeSession(session) }
                        }
                    }, description)
                }
            }
            override fun onSetSuccess() = Unit
            override fun onCreateFailure(error: String) {
                executor.execute { closeSession(session) }
            }
            override fun onSetFailure(error: String) {
                executor.execute { closeSession(session) }
            }
        }, MediaConstraints())
    }

    private fun peerObserver(session: Session): PeerConnection.Observer = webRtc.peerObserver(
        onIceCandidate = { candidate ->
            executor.execute {
                if (!isActive(session)) return@execute
                sendSignal(signal("cand", session.id).put("c", webRtc.candidateJson(candidate)))
            }
        },
        onDataChannel = { channel ->
            executor.execute {
                if (!isActive(session)) {
                    webRtc.disposeDataChannel(channel)
                    return@execute
                }
                if (channel.label() != PROBE_CHANNEL) {
                    webRtc.disposeDataChannel(channel)
                    return@execute
                }
                session.dataChannel?.let(webRtc::disposeDataChannel)
                session.dataChannel = channel
                channel.registerObserver(object : DataChannel.Observer {
                    override fun onBufferedAmountChange(previousAmount: Long) = Unit
                    override fun onStateChange() = Unit
                    override fun onMessage(buffer: DataChannel.Buffer) {
                        if (!buffer.binary) return
                        val source = buffer.data.slice()
                        val bytes = ByteArray(source.remaining())
                        source.get(bytes)
                        executor.execute {
                            if (!isActive(session) || session.dataChannel !== channel) return@execute
                            channel.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), true))
                        }
                    }
                })
            }
        },
    )

    private fun addRemoteCandidate(frame: JSONObject) {
        val session = active?.takeIf { it.id == frame.optString("id") } ?: return
        val iceCandidate = webRtc.remoteCandidate(frame, session.id) ?: return
        if (session.remoteDescriptionSet) {
            session.peerConnection?.addIceCandidate(iceCandidate)
        } else {
            session.pendingRemoteCandidates += iceCandidate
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
                            sendSignal(signal("route", session.id).put("route", route))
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



    private fun closeSession(session: Session) {
        if (!isActive(session)) return
        active = null
        session.timeout?.cancel(false)
        session.statsPoll?.cancel(false)
        session.dataChannel?.let(webRtc::disposeDataChannel)
        session.dataChannel = null
        session.peerConnection?.let(webRtc::disposePeerConnection)
        session.peerConnection = null
        log("route-test: id=${session.id} route=${session.route} closed")
    }

    private fun isActive(session: Session): Boolean = active === session

    private fun signal(kind: String, id: String): JSONObject = JSONObject()
        .put("t", "sig")
        .put("k", kind)
        .put("id", id)

    private class Session(val id: String, val relayOnly: Boolean) {
        var peerConnection: PeerConnection? = null
        var dataChannel: DataChannel? = null
        var timeout: ScheduledFuture<*>? = null
        var statsPoll: ScheduledFuture<*>? = null
        val pendingRemoteCandidates = ArrayList<IceCandidate>()
        var remoteDescriptionSet = false
        var route = "unknown"
        var routeReported = false
    }

    companion object {
        private val TEST_ID = Regex("^[A-Za-z0-9_-]{1,32}$")
        private const val PROBE_CHANNEL = "probe"
        private const val SESSION_TIMEOUT_SECONDS = 120L

        private const val STATS_POLL_MS = 500L

        /** The relay echo response is the original object so no payload fields are changed. */
        internal fun echoResponse(frame: JSONObject): JSONObject? =
            frame.takeIf { it.optString("t") == "sig" && it.optString("k") == "echo" }
    }
}
