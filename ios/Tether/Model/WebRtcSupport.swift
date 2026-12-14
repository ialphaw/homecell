import Foundation
import TetherCore
import WebRTC

enum WebRtcSupportError: LocalizedError {
    case invalidTurnURL
    case turnResponse
    case turnHTTP(Int)
    case peerConnectionUnavailable
    case dataChannelUnavailable
    case offerUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidTurnURL: "Invalid TURN endpoint"
        case .turnResponse: "Invalid TURN response"
        case .turnHTTP(let status): "TURN request failed (HTTP \(status))"
        case .peerConnectionUnavailable: "Could not create the WebRTC connection"
        case .dataChannelUnavailable: "Could not create the WebRTC data channel"
        case .offerUnavailable: "Could not create a WebRTC offer"
        }
    }
}

enum WebRtcSupport {
    struct SelectedRoute {
        let displayName: String
        let description: String
    }

    /// Data channels only: WebRTC's own audio stays off, so it never sets the audio session's category (that reset
    /// the call's speaker choice mid-call) nor activates the session; CallKit and CallAudio own it.
    private static let factory: RTCPeerConnectionFactory = {
        let audio = RTCAudioSession.sharedInstance()
        audio.useManualAudio = true
        audio.isAudioEnabled = false
        return RTCPeerConnectionFactory()
    }()

    static let stunOnlyServers = [RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478"])]

    static func peerConnection(iceServers: [RTCIceServer], policy: RTCIceTransportPolicy = .all,
                               delegate: RTCPeerConnectionDelegate) -> RTCPeerConnection? {
        let configuration = RTCConfiguration()
        configuration.iceServers = iceServers
        configuration.iceTransportPolicy = policy
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        return factory.peerConnection(with: configuration, constraints: constraints, delegate: delegate)
    }

    static func unreliableDataChannel(on peerConnection: RTCPeerConnection, label: String) -> RTCDataChannel? {
        let configuration = RTCDataChannelConfiguration()
        configuration.isOrdered = false
        configuration.maxRetransmits = 0
        return peerConnection.dataChannel(forLabel: label, configuration: configuration)
    }

    static func createOffer(on peerConnection: RTCPeerConnection, iceRestart: Bool = false) async throws -> RTCSessionDescription {
        let mandatory: [String: String]? = iceRestart ? ["IceRestart": "true"] : nil
        let constraints = RTCMediaConstraints(mandatoryConstraints: mandatory, optionalConstraints: nil)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTCSessionDescription, Error>) in
            peerConnection.offer(for: constraints) { description, error in
                if let error { continuation.resume(throwing: error) }
                else if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: WebRtcSupportError.offerUnavailable) }
            }
        }
    }

    static func setLocalDescription(_ description: RTCSessionDescription, on peerConnection: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.setLocalDescription(description) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    static func setRemoteDescription(_ description: RTCSessionDescription, on peerConnection: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            peerConnection.setRemoteDescription(description) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: ()) }
            }
        }
    }

    static func fetchTurnServers(config: RelayConfig, timeoutInterval: TimeInterval = 15) async throws -> [RTCIceServer] {
        let root = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/v1/rooms/\(config.room)/turn?role=client") else {
            throw WebRtcSupportError.invalidTurnURL
        }
        var request = URLRequest(url: url, timeoutInterval: timeoutInterval)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.clientSecret)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw WebRtcSupportError.turnResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw WebRtcSupportError.turnHTTP(response.statusCode)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["iceServers"] as? [[String: Any]] else {
            throw WebRtcSupportError.turnResponse
        }
        let servers = entries.compactMap { entry -> RTCIceServer? in
            let urls = entry["urls"] as? [String] ?? (entry["urls"] as? String).map { [$0] } ?? []
            guard !urls.isEmpty else { return nil }
            return RTCIceServer(urlStrings: urls,
                                username: entry["username"] as? String,
                                credential: entry["credential"] as? String)
        }
        guard !servers.isEmpty else { throw WebRtcSupportError.turnResponse }
        return servers
    }

    static func selectedRoute(from peerConnection: RTCPeerConnection) async -> SelectedRoute? {
        await withCheckedContinuation { (continuation: CheckedContinuation<SelectedRoute?, Never>) in
            peerConnection.statistics { report in
                continuation.resume(returning: route(from: report))
            }
        }
    }

    private static func route(from report: RTCStatisticsReport) -> SelectedRoute? {
        let stats = Array(report.statistics.values)
        let candidateByID = Dictionary(uniqueKeysWithValues: stats
            .filter { $0.type == "local-candidate" || $0.type == "remote-candidate" }
            .map { ($0.id, $0) })
        guard let pair = stats.first(where: { stat in
            guard stat.type == "candidate-pair",
                  valueString(stat.values["state"]) == "succeeded" else { return false }
            return valueBool(stat.values["selected"]) || valueBool(stat.values["nominated"])
        }),
        let localID = valueString(pair.values["localCandidateId"]),
        let remoteID = valueString(pair.values["remoteCandidateId"]),
        let local = candidateByID[localID],
        let remote = candidateByID[remoteID] else { return nil }

        let localType = valueString(local.values["candidateType"]) ?? "unknown"
        let localProtocol = valueString(local.values["protocol"]) ?? "unknown"
        let remoteType = valueString(remote.values["candidateType"]) ?? "unknown"
        let remoteProtocol = valueString(remote.values["protocol"]) ?? "unknown"
        let relayCandidate = localType == "relay" ? local : (remoteType == "relay" ? remote : nil)
        let relayProtocol = relayCandidate.flatMap { valueString($0.values["relayProtocol"]) }
            ?? relayCandidate.flatMap { valueString($0.values["protocol"]) }
        let displayName = relayProtocol.map { "via TURN (\($0.lowercased()))" } ?? "direct"
        var description = "\(localType)/\(localProtocol) -> \(remoteType)/\(remoteProtocol)"
        if localType == "relay", let relayProtocol, !relayProtocol.isEmpty {
            description += " via \(relayProtocol)"
        }
        return SelectedRoute(displayName: displayName, description: description)
    }

    private static func valueString(_ value: NSObject?) -> String? { value as? String }
    private static func valueBool(_ value: NSObject?) -> Bool { (value as? NSNumber)?.boolValue ?? false }
}

final class WebRtcPeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private let iceStateChanged: (RTCIceConnectionState) -> Void
    private let candidateGenerated: (RTCIceCandidate) -> Void
    private let dataChannelOpened: (RTCDataChannel) -> Void

    init(iceStateChanged: @escaping (RTCIceConnectionState) -> Void,
         candidateGenerated: @escaping (RTCIceCandidate) -> Void,
         dataChannelOpened: @escaping (RTCDataChannel) -> Void = { _ in }) {
        self.iceStateChanged = iceStateChanged
        self.candidateGenerated = candidateGenerated
        self.dataChannelOpened = dataChannelOpened
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        iceStateChanged(newState)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        candidateGenerated(candidate)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannelOpened(dataChannel)
    }
}

final class WebRtcDataChannelDelegate: NSObject, RTCDataChannelDelegate, @unchecked Sendable {
    private let stateChanged: (RTCDataChannel) -> Void
    private let messageReceived: (RTCDataChannel, RTCDataBuffer) -> Void

    init(stateChanged: @escaping (RTCDataChannel) -> Void,
         messageReceived: @escaping (RTCDataChannel, RTCDataBuffer) -> Void) {
        self.stateChanged = stateChanged
        self.messageReceived = messageReceived
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) { stateChanged(dataChannel) }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        messageReceived(dataChannel, buffer)
    }
}
