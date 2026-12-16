package app.tether.relay

import android.content.Context
import java.io.IOException
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport

/** Shared native WebRTC setup and relay signaling helpers used by the route test and call audio. */
internal class WebRtcSupport(context: Context, private val http: OkHttpClient) {
    private val appContext = context.applicationContext

    fun createPeerConnection(
        configuration: PeerConnection.RTCConfiguration,
        observer: PeerConnection.Observer,
    ): PeerConnection? = factory().createPeerConnection(configuration, observer)

    /** Requests this phone's short-lived TURN credentials. The caller chooses its own fallback policy. */
    fun fetchIceServers(config: RelayConfig, timeoutSeconds: Long = 10): List<PeerConnection.IceServer> {
        val request = Request.Builder()
            .url("${config.endpoint()}/v1/rooms/${config.room}/turn?role=phone")
            .header("Authorization", "Bearer ${config.phoneSecret}")
            .post(ByteArray(0).toRequestBody(null))
            .build()
        val call = RelayTls.client(http, config.certPin()).newCall(request)
        call.timeout().timeout(timeoutSeconds, java.util.concurrent.TimeUnit.SECONDS)
        val body = call.execute().use { response ->
            if (!response.isSuccessful) throw IOException("TURN request failed")
            response.body?.string() ?: throw IOException("TURN response body missing")
        }
        val iceServers = JSONObject(body).getJSONArray("iceServers")
        val result = ArrayList<PeerConnection.IceServer>(iceServers.length())
        for (index in 0 until iceServers.length()) {
            val server = iceServers.getJSONObject(index)
            val urls = when (val raw = server.opt("urls")) {
                is String -> listOf(raw)
                is JSONArray -> (0 until raw.length()).mapNotNull { raw.optString(it).takeIf(String::isNotBlank) }
                else -> emptyList()
            }
            if (urls.isEmpty()) continue
            val builder = PeerConnection.IceServer.builder(urls)
            server.optString("username").takeIf(String::isNotEmpty)?.let(builder::setUsername)
            server.optString("credential").takeIf(String::isNotEmpty)?.let(builder::setPassword)
            result += builder.createIceServer()
        }
        if (result.isEmpty()) throw IOException("TURN response had no ICE servers")
        return result
    }

    fun peerObserver(
        onIceCandidate: (IceCandidate) -> Unit = {},
        onDataChannel: (DataChannel) -> Unit = {},
        onIceConnectionState: (PeerConnection.IceConnectionState) -> Unit = {},
    ): PeerConnection.Observer = object : PeerConnection.Observer {
        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) = onIceConnectionState(state)
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) = Unit
        override fun onIceCandidate(iceCandidate: IceCandidate) = onIceCandidate(iceCandidate)
        override fun onIceCandidatesRemoved(candidates: Array<IceCandidate>) = Unit
        override fun onAddStream(stream: org.webrtc.MediaStream) = Unit
        override fun onRemoveStream(stream: org.webrtc.MediaStream) = Unit
        override fun onDataChannel(dataChannel: DataChannel) = onDataChannel(dataChannel)
        override fun onRenegotiationNeeded() = Unit
    }

    fun candidateJson(candidate: IceCandidate): JSONObject = JSONObject()
        .put("sdpMid", candidate.sdpMid ?: "")
        .put("sdpMLineIndex", candidate.sdpMLineIndex)
        .put("candidate", candidate.sdp)

    fun remoteCandidate(message: JSONObject, expectedId: String): IceCandidate? {
        if (message.optString("id") != expectedId) return null
        val value = message.optJSONObject("c") ?: return null
        val mid = value.optString("sdpMid")
        val line = value.optInt("sdpMLineIndex", -1)
        val candidate = value.optString("candidate")
        if (line < 0 || candidate.isBlank()) return null
        return IceCandidate(mid, line, candidate)
    }

    /** Describes the selected candidate pair, or null until ICE has nominated one. */
    fun routeFrom(report: RTCStatsReport): String? {
        val stats = report.statsMap.values
        val pair = stats.firstOrNull {
            it.type == "candidate-pair" &&
                it.members["state"] == "succeeded" &&
                it.members["nominated"] == true
        } ?: return null
        val localId = pair.members["localCandidateId"] as? String ?: return null
        val remoteId = pair.members["remoteCandidateId"] as? String ?: return null
        val local = report.statsMap[localId] ?: return null
        val remote = report.statsMap[remoteId] ?: return null
        val localType = local.members["candidateType"] as? String ?: return null
        val localProtocol = local.members["protocol"] as? String ?: return null
        val remoteType = remote.members["candidateType"] as? String ?: return null
        val remoteProtocol = remote.members["protocol"] as? String ?: return null
        val route = "$localType/$localProtocol -> $remoteType/$remoteProtocol"
        val relayProtocol = pair.members["relayProtocol"] as? String
        return if ((localType == "relay" || remoteType == "relay") && !relayProtocol.isNullOrBlank()) "$route via $relayProtocol" else route
    }

    fun disposeDataChannel(channel: DataChannel) {
        runCatching { channel.unregisterObserver() }
        runCatching { channel.close() }
        runCatching { channel.dispose() }
    }

    fun disposePeerConnection(peerConnection: PeerConnection) {
        runCatching { peerConnection.close() }
        runCatching { peerConnection.dispose() }
    }

    fun stunOnly(): List<PeerConnection.IceServer> = listOf(
        PeerConnection.IceServer.builder("stun:stun.cloudflare.com:3478").createIceServer(),
    )

    private fun factory(): PeerConnectionFactory = synchronized(FACTORY_LOCK) {
        sharedFactory ?: run {
            PeerConnectionFactory.initialize(
                PeerConnectionFactory.InitializationOptions.builder(appContext).createInitializationOptions(),
            )
            PeerConnectionFactory.builder().createPeerConnectionFactory().also { sharedFactory = it }
        }
    }

    private companion object {
        private val FACTORY_LOCK = Any()
        @Volatile private var sharedFactory: PeerConnectionFactory? = null
    }
}
