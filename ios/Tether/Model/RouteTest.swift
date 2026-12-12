import Foundation
import Network
import Perception
import TetherCore
import WebRTC

struct RouteTestPhaseResult: Identifiable {
    let id = UUID()
    let phase: String
    let route: String
    let sent: Int
    let received: Int
    let rttMedianMs: Double?
    let rttP95Ms: Double?
    let rttMaxMs: Double?
    let longestGapMs: Double
    let stalls: Int
    let connectMs: Double?
    let failure: String?

    var lossPercent: Double {
        sent == 0 ? 0 : Double(max(0, sent - received)) * 100 / Double(sent)
    }
}

private struct RouteTestCandidateSignal: Sendable {
    let sdpMid: String
    let sdpMLineIndex: Int32
    let candidate: String
}

@MainActor @Perceptible
final class RouteTestRunner {
    private enum Phase: CaseIterable {
        case relay, bestRoute, turnOnly

        var title: String {
            switch self {
            case .relay: "Relay (WebSocket)"
            case .bestRoute: "WebRTC best route"
            case .turnOnly: "WebRTC TURN only"
            }
        }
    }

    private struct Metrics {
        var sent = 0
        var received = 0
        var sentAtMs: [UInt32: UInt64] = [:]
        var seen = Set<UInt32>()
        var rtts: [Double] = []
        var lastArrivalMs: UInt64?
        var longestGapMs: Double = 0
        var stalls = 0

        mutating func recordSent(sequence: UInt32, timestampMs: UInt64) {
            sent += 1
            sentAtMs[sequence] = timestampMs
        }

        mutating func recordReceived(sequence: UInt32, timestampMs: UInt64, arrivalMs: UInt64) {
            guard sentAtMs[sequence] != nil, seen.insert(sequence).inserted else { return }
            received += 1
            rtts.append(Double(arrivalMs >= timestampMs ? arrivalMs - timestampMs : 0))
            if let lastArrivalMs {
                let gap = Double(arrivalMs >= lastArrivalMs ? arrivalMs - lastArrivalMs : 0)
                longestGapMs = max(longestGapMs, gap)
                if gap > 300 { stalls += 1 }
            }
            lastArrivalMs = arrivalMs
        }

        var sortedRtts: [Double] { rtts.sorted() }

        func percentile(_ fraction: Double) -> Double? {
            let sorted = sortedRtts
            guard !sorted.isEmpty else { return nil }
            if fraction == 0.5, sorted.count.isMultiple(of: 2) {
                let upper = sorted.count / 2
                return (sorted[upper - 1] + sorted[upper]) / 2
            }
            let index = min(sorted.count - 1, max(0, Int(ceil(fraction * Double(sorted.count))) - 1))
            return sorted[index]
        }

        var maxRtt: Double? { rtts.max() }
    }

    @PerceptionIgnored private let link: TetherLink
    @PerceptionIgnored private let pathMonitor = NWPathMonitor()
    @PerceptionIgnored private var pathMonitorStarted = false
    @PerceptionIgnored private var factory: RTCPeerConnectionFactory?
    @PerceptionIgnored private var peerDelegate: RouteTestPeerDelegate?
    @PerceptionIgnored private var dataDelegate: RouteTestDataChannelDelegate?
    @PerceptionIgnored private var peerConnection: RTCPeerConnection?
    @PerceptionIgnored private var dataChannel: RTCDataChannel?
    @PerceptionIgnored private var currentPhase: Phase?
    @PerceptionIgnored private var currentID: String?
    @PerceptionIgnored private var metrics = Metrics()
    @PerceptionIgnored private var sequence: UInt32 = 0
    @PerceptionIgnored private var offerSentAtMs: UInt64?
    @PerceptionIgnored private var connectTimeMs: Double?
    @PerceptionIgnored private var channelOpened = false
    @PerceptionIgnored private var localOfferSent = false
    @PerceptionIgnored private var remoteDescriptionSet = false
    @PerceptionIgnored private var pendingLocalCandidates: [RouteTestCandidateSignal] = []
    @PerceptionIgnored private var pendingRemoteCandidates: [RTCIceCandidate] = []
    @PerceptionIgnored private var peerFailureReason: String?
    @PerceptionIgnored private var runTask: Task<Void, Never>?

    private(set) var isRunning = false
    private(set) var currentPhaseTitle: String?
    private(set) var phaseProgress = 0.0
    private(set) var results: [RouteTestPhaseResult] = []
    private(set) var networkType = "other"
    private(set) var dateTime = ""
    private(set) var appVersion = "unknown"

    init(link: TetherLink) {
        self.link = link
    }

    var overallProgress: Double {
        min(1, (Double(results.count) + phaseProgress) / Double(Phase.allCases.count))
    }

    func start(config: RelayConfig) {
        guard !isRunning else { return }
        startPathMonitorIfNeeded()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dateTime = formatter.string(from: Date())
        appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        results = []
        phaseProgress = 0
        isRunning = true
        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(config: config)
        }
    }

    func receiveSignal(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["t"] as? String == "sig",
              let kind = object["k"] as? String else { return }

        if kind == "echo", currentPhase == .relay,
           let seq = Self.uint32(object["seq"]),
           let timestamp = Self.uint64(object["ts"]) {
            metrics.recordReceived(sequence: seq, timestampMs: timestamp, arrivalMs: Self.monotonicMilliseconds())
            return
        }

        guard let id = currentID, object["id"] as? String == id else { return }
        switch kind {
        case "answer":
            guard let sdp = object["sdp"] as? String else { return }
            setRemoteAnswer(sdp, id: id)
        case "cand":
            guard let candidateObject = object["c"] as? [String: Any],
                  let sdp = candidateObject["candidate"] as? String,
                  let mid = candidateObject["sdpMid"] as? String,
                  let line = Self.int32(candidateObject["sdpMLineIndex"]) else { return }
            let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: line, sdpMid: mid)
            if remoteDescriptionSet {
                peerConnection?.add(candidate)
            } else {
                pendingRemoteCandidates.append(candidate)
            }
        case "route":
            // The phone's route note is informational; the reported route comes from this peer's WebRTC stats.
            break
        case "bye":
            closePeerConnection()
            peerFailureReason = "Android phone closed the WebRTC connection"
        default:
            break
        }
    }

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let type: String
            if path.usesInterfaceType(.wifi) { type = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { type = "cellular" }
            else { type = "other" }
            Task { @MainActor [weak self] in self?.networkType = type }
        }
        pathMonitor.start(queue: DispatchQueue(label: "tether.route-test.path"))
    }

    private func run(config: RelayConfig) async {
        for phase in Phase.allCases {
            guard !Task.isCancelled else { break }
            currentPhase = phase
            currentPhaseTitle = phase.title
            phaseProgress = 0
            currentID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            metrics = Metrics()
            sequence = 0
            connectTimeMs = nil
            channelOpened = false
            localOfferSent = false
            remoteDescriptionSet = false
            peerFailureReason = nil
            let result: RouteTestPhaseResult
            switch phase {
            case .relay:
                result = await runRelayPhase()
            case .bestRoute:
                result = await runWebRTCPhase(config: config, relayOnly: false)
            case .turnOnly:
                result = await runWebRTCPhase(config: config, relayOnly: true)
            }
            results.append(result)
            currentPhase = nil
            currentID = nil
            phaseProgress = 0
        }
        isRunning = false
        currentPhaseTitle = nil
        runTask = nil
    }

    private func runRelayPhase() async -> RouteTestPhaseResult {
        let id = currentID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        await runProbeWindow()
        _ = sendSignal(["t": "sig", "k": "bye", "id": id])
        if let peerFailureReason {
            return makeResult(phase: Phase.relay.title, route: "failed: \(peerFailureReason)", connectMs: nil,
                              failure: peerFailureReason)
        }
        return makeResult(phase: Phase.relay.title, route: "relay websocket", connectMs: nil, failure: nil)
    }

    private func runWebRTCPhase(config: RelayConfig, relayOnly: Bool) async -> RouteTestPhaseResult {
        let phase = relayOnly ? Phase.turnOnly : Phase.bestRoute
        let id = currentID ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var route = "unknown"
        do {
            let iceServers = try await fetchTurnServers(config: config)
            try createPeerConnection(iceServers: iceServers, relayOnly: relayOnly, id: id)
            guard let pc = peerConnection else { throw RouteTestError.peerConnectionUnavailable }
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            let offer = try await createOffer(pc, constraints: constraints)
            try await setLocalDescription(offer, on: pc)
            let sdp = pc.localDescription?.sdp ?? offer.sdp
            offerSentAtMs = Self.monotonicMilliseconds()
            guard sendSignal(["t": "sig", "k": "offer", "id": id, "sdp": sdp, "relayOnly": relayOnly]) else {
                throw RouteTestError.relayDisconnected
            }
            localOfferSent = true
            flushLocalCandidates(id: id)

            let deadline = Self.monotonicMilliseconds() + 15_000
            while !channelOpened && peerFailureReason == nil && Self.monotonicMilliseconds() < deadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let peerFailureReason { throw RouteTestError.peerFailure(peerFailureReason) }
            guard channelOpened else { throw RouteTestError.openTimedOut }

            await runProbeWindow()
            if let peerFailureReason { throw RouteTestError.peerFailure(peerFailureReason) }
            if let pc = peerConnection {
                route = await selectedRoute(from: pc) ?? "unknown"
            }
            _ = sendSignal(["t": "sig", "k": "bye", "id": id])
            closePeerConnection()
            return makeResult(phase: phase.title, route: route, connectMs: connectTimeMs, failure: nil)
        } catch {
            _ = sendSignal(["t": "sig", "k": "bye", "id": id])
            closePeerConnection()
            phaseProgress = 1
            return makeResult(phase: phase.title, route: "failed: \(error.localizedDescription)", connectMs: connectTimeMs,
                              failure: error.localizedDescription)
        }
    }

    private func runProbeWindow() async {
        let startedAt = Self.monotonicMilliseconds()
        let sender = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.currentPhase != nil {
                self.sendProbePacket()
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        while true {
            let elapsed = Self.monotonicMilliseconds() - startedAt
            phaseProgress = min(1, Double(elapsed) / 30_000)
            if elapsed >= 30_000 || peerFailureReason != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        phaseProgress = 1
        sender.cancel()
    }

    private func sendProbePacket() {
        guard let phase = currentPhase else { return }
        let seq = sequence
        sequence &+= 1
        let timestampMs = Self.monotonicMilliseconds()
        switch phase {
        case .relay:
            guard currentID != nil else { return }
            let frame: [String: Any] = [
                "t": "sig", "k": "echo", "seq": Int(seq), "ts": NSNumber(value: timestampMs),
                "pad": String(repeating: "x", count: 160),
            ]
            if sendSignal(frame) { metrics.recordSent(sequence: seq, timestampMs: timestampMs) }
            else { peerFailureReason = "Relay disconnected" }
        case .bestRoute, .turnOnly:
            guard channelOpened, let channel = dataChannel else { return }
            let packet = Self.packet(sequence: seq, timestampMs: timestampMs)
            if channel.sendData(RTCDataBuffer(data: packet, isBinary: true)) {
                metrics.recordSent(sequence: seq, timestampMs: timestampMs)
            } else if channel.readyState != .open {
                peerFailureReason = "Data channel closed"
            }
        }
    }

    private func createPeerConnection(iceServers: [RTCIceServer], relayOnly: Bool, id: String) throws {
        let factory = self.factory ?? RTCPeerConnectionFactory()
        self.factory = factory
        let configuration = RTCConfiguration()
        configuration.iceServers = iceServers
        configuration.iceTransportPolicy = relayOnly ? .relay : .all
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let delegate = RouteTestPeerDelegate(owner: self, id: id)
        guard let pc = factory.peerConnection(with: configuration, constraints: constraints, delegate: delegate) else {
            throw RouteTestError.peerConnectionUnavailable
        }
        peerDelegate = delegate
        peerConnection = pc
        let dataConfig = RTCDataChannelConfiguration()
        dataConfig.isOrdered = false
        dataConfig.maxRetransmits = 0
        guard let channel = pc.dataChannel(forLabel: "probe", configuration: dataConfig) else {
            throw RouteTestError.dataChannelUnavailable
        }
        let channelDelegate = RouteTestDataChannelDelegate(owner: self, id: id)
        dataDelegate = channelDelegate
        dataChannel = channel
        channel.delegate = channelDelegate
    }

    private func createOffer(_ pc: RTCPeerConnection, constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTCSessionDescription, Error>) in
            pc.offer(for: constraints) { description, error in
                if let error { continuation.resume(throwing: error) }
                else if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: RouteTestError.offerUnavailable) }
            }
        }
    }

    private func setLocalDescription(_ description: RTCSessionDescription, on pc: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(description) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func setRemoteAnswer(_ sdp: String, id: String) {
        guard id == currentID, let pc = peerConnection else { return }
        let answer = RTCSessionDescription(type: .answer, sdp: sdp)
        pc.setRemoteDescription(answer) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.currentID == id else { return }
                if let error {
                    self.peerFailureReason = error.localizedDescription
                    return
                }
                self.remoteDescriptionSet = true
                let candidates = self.pendingRemoteCandidates
                self.pendingRemoteCandidates.removeAll(keepingCapacity: true)
                for candidate in candidates { self.peerConnection?.add(candidate) }
            }
        }
    }

    private func fetchTurnServers(config: RelayConfig) async throws -> [RTCIceServer] {
        let root = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/v1/rooms/\(config.room)/turn?role=client") else {
            throw RouteTestError.invalidTurnURL
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.clientSecret)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw RouteTestError.turnResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw RouteTestError.turnHTTP(response.statusCode)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["iceServers"] as? [[String: Any]] else {
            throw RouteTestError.turnResponse
        }
        let servers = entries.compactMap { entry -> RTCIceServer? in
            let urls = entry["urls"] as? [String] ?? (entry["urls"] as? String).map { [$0] } ?? []
            guard !urls.isEmpty else { return nil }
            return RTCIceServer(urlStrings: urls,
                                username: entry["username"] as? String,
                                credential: entry["credential"] as? String)
        }
        guard !servers.isEmpty else { throw RouteTestError.turnResponse }
        return servers
    }

    private func flushLocalCandidates(id: String) {
        let candidates = pendingLocalCandidates
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        for candidate in candidates { sendCandidate(candidate, id: id) }
    }

    fileprivate func candidateGenerated(id: String, candidate: RouteTestCandidateSignal) {
        guard id == currentID else { return }
        guard localOfferSent else {
            pendingLocalCandidates.append(candidate)
            return
        }
        sendCandidate(candidate, id: id)
    }

    private func sendCandidate(_ candidate: RouteTestCandidateSignal, id: String) {
        _ = sendSignal([
            "t": "sig", "k": "cand", "id": id,
            "c": ["sdpMid": candidate.sdpMid,
                  "sdpMLineIndex": Int(candidate.sdpMLineIndex),
                  "candidate": candidate.candidate],
        ])
    }

    fileprivate func channelStateChanged(id: String, isOpen: Bool) {
        guard id == currentID, isOpen, !channelOpened else { return }
        channelOpened = true
        if let offerSentAtMs {
            let now = Self.monotonicMilliseconds()
            connectTimeMs = Double(now >= offerSentAtMs ? now - offerSentAtMs : 0)
        }
    }

    fileprivate func channelMessageReceived(id: String, data: Data, isBinary: Bool) {
        guard id == currentID, currentPhase == .bestRoute || currentPhase == .turnOnly,
              isBinary, data.count >= 12 else { return }
        let sequence = UInt32(data[0]) << 24 | UInt32(data[1]) << 16 | UInt32(data[2]) << 8 | UInt32(data[3])
        var timestamp: UInt64 = 0
        for index in 4..<12 { timestamp = (timestamp << 8) | UInt64(data[index]) }
        metrics.recordReceived(sequence: sequence, timestampMs: timestamp, arrivalMs: Self.monotonicMilliseconds())
    }

    fileprivate func peerConnectionFailed(id: String) {
        guard id == currentID else { return }
        peerFailureReason = "ICE connection failed"
    }

    private func selectedRoute(from pc: RTCPeerConnection) async -> String? {
        await withCheckedContinuation { continuation in
            pc.statistics { report in
                continuation.resume(returning: Self.route(from: report))
            }
        }
    }

    nonisolated private static func route(from report: RTCStatisticsReport) -> String? {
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
        var route = "\(localType)/\(localProtocol) -> \(remoteType)/\(remoteProtocol)"
        if localType == "relay", let relayProtocol = valueString(local.values["relayProtocol"]), !relayProtocol.isEmpty {
            route += " via \(relayProtocol)"
        }
        return route
    }

    private func closePeerConnection() {
        dataChannel?.delegate = nil
        dataChannel?.close()
        peerConnection?.close()
        dataChannel = nil
        peerConnection = nil
        peerDelegate = nil
        dataDelegate = nil
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        pendingRemoteCandidates.removeAll(keepingCapacity: true)
        localOfferSent = false
        remoteDescriptionSet = false
        channelOpened = false
        peerFailureReason = nil
        offerSentAtMs = nil
    }

    private func sendSignal(_ object: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return false }
        return link.sendRelaySignal(json)
    }

    private func makeResult(phase: String, route: String, connectMs: Double?, failure: String?) -> RouteTestPhaseResult {
        RouteTestPhaseResult(phase: phase, route: route, sent: metrics.sent, received: metrics.received,
                             rttMedianMs: metrics.percentile(0.5), rttP95Ms: metrics.percentile(0.95),
                             rttMaxMs: metrics.maxRtt, longestGapMs: metrics.longestGapMs,
                             stalls: metrics.stalls, connectMs: connectMs, failure: failure)
    }

    private static func packet(sequence: UInt32, timestampMs: UInt64) -> Data {
        var packet = Data(repeating: 0, count: 160)
        packet[0] = UInt8((sequence >> 24) & 0xff)
        packet[1] = UInt8((sequence >> 16) & 0xff)
        packet[2] = UInt8((sequence >> 8) & 0xff)
        packet[3] = UInt8(sequence & 0xff)
        for index in 0..<8 {
            packet[4 + index] = UInt8((timestampMs >> UInt64((7 - index) * 8)) & 0xff)
        }
        return packet
    }

    private static func uint32(_ value: Any?) -> UInt32? {
        guard let number = value as? NSNumber, number.doubleValue >= 0,
              number.doubleValue <= Double(UInt32.max) else { return nil }
        return number.uint32Value
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, number.doubleValue >= 0 else { return nil }
        return number.uint64Value
    }

    private static func int32(_ value: Any?) -> Int32? {
        guard let number = value as? NSNumber,
              number.int64Value >= Int64(Int32.min), number.int64Value <= Int64(Int32.max) else { return nil }
        return number.int32Value
    }

    private static func monotonicMilliseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    nonisolated private static func valueString(_ value: NSObject?) -> String? {
        value as? String
    }

    nonisolated private static func valueBool(_ value: NSObject?) -> Bool {
        (value as? NSNumber)?.boolValue ?? false
    }
}

private enum RouteTestError: LocalizedError {
    case invalidTurnURL
    case turnResponse
    case turnHTTP(Int)
    case relayDisconnected
    case peerConnectionUnavailable
    case dataChannelUnavailable
    case offerUnavailable
    case openTimedOut
    case peerFailure(String)

    var errorDescription: String? {
        switch self {
        case .invalidTurnURL: "Invalid TURN endpoint"
        case .turnResponse: "Invalid TURN response"
        case .turnHTTP(let status): "TURN request failed (HTTP \(status))"
        case .relayDisconnected: "Relay disconnected before the offer was sent"
        case .peerConnectionUnavailable: "Could not create the WebRTC connection"
        case .dataChannelUnavailable: "Could not create the probe data channel"
        case .offerUnavailable: "Could not create a WebRTC offer"
        case .openTimedOut: "Data channel did not open within 15 seconds"
        case .peerFailure(let reason): reason
        }
    }
}

private final class RouteTestPeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private weak var owner: RouteTestRunner?
    private let id: String

    init(owner: RouteTestRunner, id: String) {
        self.owner = owner
        self.id = id
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        guard newState == .failed else { return }
        let owner = owner
        let id = id
        Task { @MainActor [weak owner] in owner?.peerConnectionFailed(id: id) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let signal = RouteTestCandidateSignal(sdpMid: candidate.sdpMid ?? "",
                                              sdpMLineIndex: candidate.sdpMLineIndex,
                                              candidate: candidate.sdp)
        let owner = owner
        let id = id
        Task { @MainActor [weak owner] in owner?.candidateGenerated(id: id, candidate: signal) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

private final class RouteTestDataChannelDelegate: NSObject, RTCDataChannelDelegate, @unchecked Sendable {
    private weak var owner: RouteTestRunner?
    private let id: String

    init(owner: RouteTestRunner, id: String) {
        self.owner = owner
        self.id = id
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let open = dataChannel.readyState == .open
        let owner = owner
        let id = id
        Task { @MainActor [weak owner] in owner?.channelStateChanged(id: id, isOpen: open) }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let data = buffer.data as Data
        let isBinary = buffer.isBinary
        let owner = owner
        let id = id
        Task { @MainActor [weak owner] in owner?.channelMessageReceived(id: id, data: data, isBinary: isBinary) }
    }
}
