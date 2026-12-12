import Foundation
import Perception
import TetherCore
import WebRTC

@Perceptible
final class RtcAudioPath: AudioSidePath, @unchecked Sendable {
    enum State: Equatable {
        case off
        case connecting
        case webrtc(route: String)
        case relay
    }

    struct StatsSnapshot: Sendable {
        var path: String
        var rtcFramesTx: Int
        var relayFramesTx: Int
        var rtcSwitches: Int
    }

    private struct Metrics {
        var path = "relay"
        var rtcFramesTx = 0
        var relayFramesTx = 0
        var rtcSwitches = 0

        mutating func recordPath(_ newPath: String) {
            guard path != newPath else { return }
            path = newPath
            rtcSwitches += 1
        }
    }

    @PerceptionIgnored private let link: TetherLink
    @PerceptionIgnored private let relayConfig: @MainActor () -> RelayConfig?
    @PerceptionIgnored private let lock = NSLock()
    @PerceptionIgnored private var sendAttemptID: String?
    @PerceptionIgnored private var sendChannel: RTCDataChannel?
    @PerceptionIgnored private var sendCipher: RtcAudioCipher?
    @PerceptionIgnored private var sendHealth = RtcHealth()
    @PerceptionIgnored private var metrics = Metrics()
    @PerceptionIgnored private var pendingRtcFrames: [ReceivedFrameKey: Int] = [:]

    @PerceptionIgnored private var peerConnection: RTCPeerConnection?
    @PerceptionIgnored private var peerDelegate: WebRtcPeerDelegate?
    @PerceptionIgnored private var dataDelegate: WebRtcDataChannelDelegate?
    @PerceptionIgnored private var currentID: String?
    @PerceptionIgnored private var offerSent = false
    @PerceptionIgnored private var remoteDescriptionSet = false
    @PerceptionIgnored private var pendingLocalCandidates: [RtcCandidate] = []
    @PerceptionIgnored private var pendingRemoteCandidates: [RtcCandidate] = []
    @PerceptionIgnored private var setupTask: Task<Void, Never>?
    @PerceptionIgnored private var monitorTask: Task<Void, Never>?
    @PerceptionIgnored private var keepaliveTask: Task<Void, Never>?
    @PerceptionIgnored private var retryTask: Task<Void, Never>?
    @PerceptionIgnored private var retryCount = 0
    @PerceptionIgnored private var desired = false
    @PerceptionIgnored private var hasBeenHealthy = false
    @PerceptionIgnored private var routeName = "unknown"
    @PerceptionIgnored private var lastRouteQueryAt: Int64 = 0
    @PerceptionIgnored private var failureReason: String?

    private(set) var state: State = .off

    private struct ReceivedFrameKey: Hashable {
        let codec: UInt8
        let seq: UInt16
        let payload: Data

        init(_ frame: AudioFrame) {
            codec = frame.codec.rawValue
            seq = frame.seq
            payload = frame.payload
        }
    }

    init(link: TetherLink, relayConfig: @escaping @MainActor () -> RelayConfig?) {
        self.link = link
        self.relayConfig = relayConfig
    }

    /// Called by TetherLink on its queue. Snapshot under the lock, then let WebRTC's thread-safe send run without
    /// holding it; a concurrent close simply makes sendData return false and the caller uses relay instead.
    func trySendAudio(_ frame: AudioFrame) -> Bool {
        lock.lock()
        let channel = sendChannel
        let cipher = sendCipher
        let healthy = sendHealth.isHealthy(at: Self.monotonicMilliseconds())
        let attemptID = sendAttemptID
        lock.unlock()

        var sent = false
        if healthy, let channel, channel.readyState == .open, let cipher,
           let packet = try? cipher.seal(.audio, frame.encoded()) {
            sent = channel.sendData(RTCDataBuffer(data: packet, isBinary: true))
        }

        lock.lock()
        if attemptID == sendAttemptID {
            if sent {
                metrics.rtcFramesTx += 1
                metrics.recordPath("webrtc")
            } else {
                metrics.relayFramesTx += 1
                metrics.recordPath("relay")
            }
        }
        lock.unlock()
        return sent
    }

    func statsSnapshot() -> StatsSnapshot {
        lock.lock(); defer { lock.unlock() }
        return StatsSnapshot(path: metrics.path, rtcFramesTx: metrics.rtcFramesTx,
                             relayFramesTx: metrics.relayFramesTx, rtcSwitches: metrics.rtcSwitches)
    }

    @MainActor func start() {
        guard link.currentTransport == "relay" else { stop(); return }
        if desired { stop() }
        desired = true
        retryCount = 0
        hasBeenHealthy = false
        routeName = "unknown"
        failureReason = nil
        lock.lock()
        metrics = Metrics()
        pendingRtcFrames.removeAll(keepingCapacity: true)
        lock.unlock()
        beginAttempt()
    }

    @MainActor func stop() {
        desired = false
        retryTask?.cancel(); retryTask = nil
        closeAttempt(sendBye: true)
        retryCount = 0
        state = .off
    }

    @MainActor func receive(_ signal: RtcSignal) {
        guard desired, RtcSignal.isValidID(signal.id), signal.id == currentID else { return }
        switch signal.k {
        case "answer":
            guard let sdp = signal.sdp, let peerConnection else { return }
            Task { @MainActor [weak self] in
                do {
                    try await WebRtcSupport.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp),
                                                                 on: peerConnection)
                    guard let self, self.currentID == signal.id else { return }
                    self.remoteDescriptionSet = true
                    let candidates = self.pendingRemoteCandidates
                    self.pendingRemoteCandidates.removeAll(keepingCapacity: true)
                    for candidate in candidates { self.addRemoteCandidate(candidate, to: peerConnection) }
                } catch {
                    self?.failAttempt(signal.id, reason: error.localizedDescription)
                }
            }
        case "cand":
            guard let candidate = signal.c else { return }
            if remoteDescriptionSet, let peerConnection {
                addRemoteCandidate(candidate, to: peerConnection)
            } else {
                pendingRemoteCandidates.append(candidate)
            }
        case "bye":
            failAttempt(signal.id, reason: "The Android phone closed the WebRTC connection", sendBye: false)
        default:
            break
        }
    }

    @MainActor private func beginAttempt() {
        guard desired else { return }
        guard link.currentTransport == "relay" else { stop(); return }
        guard let cipher = link.rtcAudioCipher() else {
            state = .relay
            scheduleRetry()
            return
        }

        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        currentID = id
        offerSent = false
        remoteDescriptionSet = false
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        pendingRemoteCandidates.removeAll(keepingCapacity: true)
        hasBeenHealthy = false
        routeName = "unknown"
        failureReason = nil
        state = .connecting
        lock.lock()
        sendAttemptID = id
        sendChannel = nil
        sendCipher = cipher
        sendHealth = RtcHealth()
        lock.unlock()

        let startedAt = Self.monotonicMilliseconds()
        monitorTask = Task { @MainActor [weak self] in await self?.monitor(id: id, startedAt: startedAt) }
        setupTask = Task { @MainActor [weak self] in await self?.setup(id: id) }
    }

    @MainActor private func setup(id: String) async {
        guard isCurrent(id) else { return }
        let config = relayConfig()
        let servers: [RTCIceServer]
        if let config, let turn = try? await WebRtcSupport.fetchTurnServers(config: config, timeoutInterval: 8) {
            servers = turn
        } else {
            servers = WebRtcSupport.stunOnlyServers
        }
        guard isCurrent(id), !Task.isCancelled else { return }

        let peer = WebRtcPeerDelegate(
            iceStateChanged: { [weak self] state in
                guard state == .failed || state == .closed else { return }
                Task { @MainActor [weak self] in self?.peerConnectionFailed(id: id) }
            },
            candidateGenerated: { [weak self] candidate in
                let signal = RtcCandidate(sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex,
                                          candidate: candidate.sdp)
                Task { @MainActor [weak self] in self?.candidateGenerated(id: id, candidate: signal) }
            })
        guard let pc = WebRtcSupport.peerConnection(iceServers: servers, delegate: peer) else {
            failAttempt(id, reason: WebRtcSupportError.peerConnectionUnavailable.localizedDescription)
            return
        }
        peerDelegate = peer
        peerConnection = pc
        guard let channel = WebRtcSupport.unreliableDataChannel(on: pc, label: "audio") else {
            failAttempt(id, reason: WebRtcSupportError.dataChannelUnavailable.localizedDescription)
            return
        }
        let data = WebRtcDataChannelDelegate(
            stateChanged: { [weak self] channel in self?.channelStateChanged(id: id, channel: channel) },
            messageReceived: { [weak self] _, buffer in
                let packet = buffer.data as Data
                let isBinary = buffer.isBinary
                self?.channelMessageReceived(id: id, packet: packet, isBinary: isBinary)
            })
        dataDelegate = data
        channel.delegate = data
        lock.lock(); sendChannel = channel; lock.unlock()

        do {
            let offer = try await WebRtcSupport.createOffer(on: pc)
            guard isCurrent(id), !Task.isCancelled else { return }
            try await WebRtcSupport.setLocalDescription(offer, on: pc)
            guard isCurrent(id), !Task.isCancelled else { return }
            let sdp = pc.localDescription?.sdp ?? offer.sdp
            link.send(MsgType.rtc, RtcSignal(k: "offer", id: id, sdp: sdp))
            offerSent = true
            flushLocalCandidates(id: id)
        } catch {
            failAttempt(id, reason: error.localizedDescription)
        }
    }

    @MainActor private func monitor(id: String, startedAt: Int64) async {
        while !Task.isCancelled, desired, currentID == id {
            let now = Self.monotonicMilliseconds()
            lock.lock()
            let health = sendHealth
            let channel = sendChannel
            lock.unlock()

            if let failureReason {
                failAttempt(id, reason: failureReason)
                return
            }
            let healthy = health.isHealthy(at: now)
            if healthy {
                if !hasBeenHealthy {
                    hasBeenHealthy = true
                    state = .webrtc(route: routeName)
                } else if case .relay = state {
                    state = .webrtc(route: routeName)
                }
                if routeName == "unknown", now - lastRouteQueryAt >= 1_000 {
                    lastRouteQueryAt = now
                    if let channel, let peerConnection,
                       let route = await WebRtcSupport.selectedRoute(from: peerConnection), currentID == id {
                        routeName = route.displayName
                        state = .webrtc(route: routeName)
                    }
                }
            } else if hasBeenHealthy {
                state = .relay
                if let unhealthyFor = health.unhealthyFor(at: now), unhealthyFor >= 3_000 {
                    failAttempt(id, reason: "WebRTC audio became unhealthy")
                    return
                }
            } else if now - startedAt >= 10_000 {
                failAttempt(id, reason: "WebRTC audio did not become healthy within 10 seconds")
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    @MainActor private func candidateGenerated(id: String, candidate: RtcCandidate) {
        guard isCurrent(id) else { return }
        guard offerSent else {
            pendingLocalCandidates.append(candidate)
            return
        }
        sendCandidate(candidate, id: id)
    }

    @MainActor private func flushLocalCandidates(id: String) {
        let candidates = pendingLocalCandidates
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        for candidate in candidates { sendCandidate(candidate, id: id) }
    }

    @MainActor private func sendCandidate(_ candidate: RtcCandidate, id: String) {
        guard isCurrent(id) else { return }
        link.send(MsgType.rtc, RtcSignal(k: "cand", id: id, c: candidate))
    }

    @MainActor private func addRemoteCandidate(_ candidate: RtcCandidate, to peerConnection: RTCPeerConnection) {
        peerConnection.add(RTCIceCandidate(sdp: candidate.candidate,
                                           sdpMLineIndex: candidate.sdpMLineIndex,
                                           sdpMid: candidate.sdpMid))
    }

    private func channelStateChanged(id: String, channel: RTCDataChannel) {
        guard channel.readyState == .open || channel.readyState == .closing || channel.readyState == .closed else { return }
        let now = Self.monotonicMilliseconds()
        let open = channel.readyState == .open
        lock.lock()
        guard sendAttemptID == id else { lock.unlock(); return }
        if open { sendHealth.channelOpened(at: now) }
        else { sendHealth.channelClosed(at: now) }
        lock.unlock()
        Task { @MainActor [weak self] in self?.handleChannelState(id: id, isOpen: open) }
    }

    @MainActor private func handleChannelState(id: String, isOpen: Bool) {
        guard isCurrent(id) else { return }
        if isOpen {
            guard keepaliveTask == nil else { return }
            keepaliveTask = Task { @MainActor [weak self] in
                while !Task.isCancelled, let self, self.currentID == id {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled, self.currentID == id else { return }
                    self.sendKeepalive(id: id)
                }
            }
        } else {
            failAttempt(id, reason: "WebRTC data channel closed")
        }
    }

    private func channelMessageReceived(id: String, packet: Data, isBinary: Bool) {
        guard isBinary else { return }
        lock.lock()
        guard sendAttemptID == id, let cipher = sendCipher else { lock.unlock(); return }
        lock.unlock()
        guard let (type, plaintext) = try? cipher.open(packet) else { return }

        let now = Self.monotonicMilliseconds()
        switch type {
        case .keepalive:
            guard plaintext.isEmpty else { return }
            lock.lock()
            if sendAttemptID == id { sendHealth.received(at: now) }
            lock.unlock()
        case .audio:
            guard let frame = AudioFrame.parse(plaintext) else { return }
            lock.lock()
            guard sendAttemptID == id else { lock.unlock(); return }
            sendHealth.received(at: now)
            pendingRtcFrames[ReceivedFrameKey(frame), default: 0] += 1
            metrics.recordPath("webrtc")
            lock.unlock()
            link.deliverSideAudio(frame)
        }
    }

    func consumeRtcFrame(_ frame: AudioFrame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = ReceivedFrameKey(frame)
        guard let count = pendingRtcFrames[key] else { return false }
        if count == 1 { pendingRtcFrames.removeValue(forKey: key) }
        else { pendingRtcFrames[key] = count - 1 }
        return true
    }

    private func sendKeepalive(id: String) {
        lock.lock()
        let channel = sendChannel
        let cipher = sendCipher
        let current = sendAttemptID == id
        lock.unlock()
        guard current, let channel, channel.readyState == .open, let cipher,
              let packet = try? cipher.seal(.keepalive, Data()) else { return }
        _ = channel.sendData(RTCDataBuffer(data: packet, isBinary: true))
    }

    @MainActor private func peerConnectionFailed(id: String) {
        guard isCurrent(id) else { return }
        failureReason = "ICE connection failed"
    }

    @MainActor private func failAttempt(_ id: String, reason: String, sendBye: Bool = true) {
        guard currentID == id else { return }
        LinkJournal.shared.add("call audio: WebRTC path failed: \(reason)")
        closeAttempt(sendBye: sendBye)
        state = .relay
        scheduleRetry()
    }

    @MainActor private func scheduleRetry() {
        guard desired, retryTask == nil else { return }
        let delay = UInt64(RtcRetry.delay(attempt: retryCount)) * 1_000_000
        retryCount += 1
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            guard self.desired, self.link.currentTransport == "relay" else { self.stop(); return }
            self.beginAttempt()
        }
    }

    @MainActor private func closeAttempt(sendBye: Bool) {
        let id = currentID
        if sendBye, let id { link.send(MsgType.rtc, RtcSignal(k: "bye", id: id)) }
        currentID = nil
        offerSent = false
        remoteDescriptionSet = false
        hasBeenHealthy = false
        failureReason = nil
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        pendingRemoteCandidates.removeAll(keepingCapacity: true)
        setupTask?.cancel(); setupTask = nil
        monitorTask?.cancel(); monitorTask = nil
        keepaliveTask?.cancel(); keepaliveTask = nil

        lock.lock()
        sendHealth.channelClosed(at: Self.monotonicMilliseconds())
        sendAttemptID = nil
        let channel = sendChannel
        sendChannel = nil
        sendCipher = nil
        lock.unlock()

        channel?.delegate = nil
        channel?.close()
        peerConnection?.close()
        peerConnection = nil
        peerDelegate = nil
        dataDelegate = nil
    }

    @MainActor private func isCurrent(_ id: String) -> Bool { desired && currentID == id }

    private static func monotonicMilliseconds() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
}
