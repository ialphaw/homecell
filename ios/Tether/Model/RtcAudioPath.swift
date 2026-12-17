import Foundation
import Observation
@_spi(TetherApp) import TetherCore
import WebRTC

@Observable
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
        var rtcRestarts: Int
        var rtcReconnects: Int
        var rtcSurvivedRelayDrops: Int
        var relayDroppedBacklog: Int
    }

    private struct Metrics {
        var path = "relay"
        var rtcFramesTx = 0
        var relayFramesTx = 0
        var rtcSwitches = 0
        var rtcRestarts = 0
        var rtcReconnects = 0
        var rtcSurvivedRelayDrops = 0
        var relayDroppedBacklog = 0

        mutating func recordPath(_ newPath: String) -> Bool {
            guard path != newPath else { return false }
            let fellBack = path == "webrtc" && newPath == "relay"
            path = newPath
            rtcSwitches += 1
            return fellBack
        }
    }

    @ObservationIgnored private let link: TetherLink
    @ObservationIgnored private let relayConfig: @MainActor () -> RelayConfig?
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var sendAttemptID: String?
    @ObservationIgnored private var sendChannel: RTCDataChannel?
    @ObservationIgnored private var sendCipher: RtcAudioCipher?
    @ObservationIgnored private var sendHealth = RtcHealth()
    @ObservationIgnored private var metrics = Metrics()
    @ObservationIgnored private var pendingRtcFrames: [ReceivedFrameKey: Int] = [:]
    @ObservationIgnored private var lastRtcAudioReceivedAtValue: Int64?
    @ObservationIgnored private var relayDropActive = false

    @ObservationIgnored private var peerConnection: RTCPeerConnection?
    @ObservationIgnored private var peerDelegate: WebRtcPeerDelegate?
    @ObservationIgnored private var dataDelegate: WebRtcDataChannelDelegate?
    @ObservationIgnored private var currentID: String?
    @ObservationIgnored private var offerSent = false
    @ObservationIgnored private var remoteDescriptionSet = false
    @ObservationIgnored private var pendingLocalCandidates: [RtcCandidate] = []
    @ObservationIgnored private var pendingRemoteCandidates: [RtcCandidate] = []
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var keepaliveTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var iceRestartTask: Task<Void, Never>?
    @ObservationIgnored private var iceRestartOfferTask: Task<Void, Never>?
    @ObservationIgnored private var iceRestartPolicy = RtcIceRestartPolicy()
    @ObservationIgnored private var iceRestartFailureReason: String?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var reconnectPending = false
    @ObservationIgnored private var desired = false
    @ObservationIgnored private var hasBeenHealthy = false
    @ObservationIgnored private var routeName = "unknown"
    @ObservationIgnored private var lastRouteQueryAt: Int64 = 0
    @ObservationIgnored private var failureReason: String?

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

    /// Called by TetherLink on its queue. Send opportunistically over WebRTC without holding the lock; the link sends
    /// the frame over relay regardless, and a concurrent close simply makes sendData return false.
    func trySendAudio(_ frame: AudioFrame) -> Bool {
        lock.lock()
        let channel = sendChannel
        let cipher = sendCipher
        let attemptID = sendAttemptID
        lock.unlock()

        var sent = false
        var fellBack = false
        if let channel, channel.readyState == .open, let cipher,
           let packet = try? cipher.seal(.audio, frame.encoded()) {
            sent = channel.sendData(RTCDataBuffer(data: packet, isBinary: true))
        }

        lock.lock()
        if attemptID == sendAttemptID {
            if sent { metrics.rtcFramesTx += 1 }
            fellBack = metrics.recordPath(sent ? "webrtc" : "relay")
        }
        lock.unlock()
        if fellBack {
            ProblemLog.shared.record(.warn, code: "call.audio_fallback", message: "WebRTC audio switched to relay")
        }
        return sent
    }

    func didSendRelayAudio(_ frame: AudioFrame) {
        lock.lock(); defer { lock.unlock() }
        metrics.relayFramesTx += 1
    }

    func didDropRelayAudio() {
        lock.lock(); defer { lock.unlock() }
        metrics.relayDroppedBacklog += 1
    }

    var lastRtcAudioReceivedAt: Int64? {
        lock.lock(); defer { lock.unlock() }
        return lastRtcAudioReceivedAtValue
    }

    func statsSnapshot() -> StatsSnapshot {
        lock.lock(); defer { lock.unlock() }
        return StatsSnapshot(path: metrics.path, rtcFramesTx: metrics.rtcFramesTx,
                             relayFramesTx: metrics.relayFramesTx, rtcSwitches: metrics.rtcSwitches,
                             rtcRestarts: metrics.rtcRestarts, rtcReconnects: metrics.rtcReconnects,
                             rtcSurvivedRelayDrops: metrics.rtcSurvivedRelayDrops,
                             relayDroppedBacklog: metrics.relayDroppedBacklog)
    }
    private func recordRelayFallbackIfNeeded() {
        lock.lock()
        let fellBack = metrics.recordPath("relay")
        lock.unlock()
        if fellBack {
            ProblemLog.shared.record(.warn, code: "call.audio_fallback", message: "WebRTC audio switched to relay")
        }
    }


    @MainActor func resetCallStats() {
        lock.lock(); defer { lock.unlock() }
        metrics = Metrics()
        pendingRtcFrames.removeAll(keepingCapacity: true)
        lastRtcAudioReceivedAtValue = nil
        relayDropActive = false
    }

    @MainActor func relayDidDrop() {
        lock.lock(); defer { lock.unlock() }
        relayDropActive = true
    }

    @MainActor func relayDidReconnect() {
        lock.lock(); defer { lock.unlock() }
        let open = sendChannel?.readyState == .open
        if relayDropActive && RtcRelayContinuityPolicy.linkBackAction(
            dataChannelOpen: open,
            rtcHealthy: sendHealth.isHealthy(at: Self.monotonicMilliseconds())
        ) == .reattach {
            metrics.rtcSurvivedRelayDrops += 1
        }
        relayDropActive = false
    }

    @MainActor func relayLinkRestored() {
        guard desired, link.currentTransport == "relay" else { return }
        start()
    }

    @MainActor func start() {
        guard link.currentTransport == "relay" else { stop(); return }
        if desired {
            lock.lock()
            let open = sendChannel?.readyState == .open
            let health = sendHealth
            lock.unlock()
            if RtcRelayContinuityPolicy.linkBackAction(
                dataChannelOpen: open,
                rtcHealthy: health.isHealthy(at: Self.monotonicMilliseconds())
            ) == .reattach { return }
            stop()
        }
        desired = true
        retryCount = 0
        reconnectPending = false
        hasBeenHealthy = false
        routeName = "unknown"
        failureReason = nil
        lock.lock()
        pendingRtcFrames.removeAll(keepingCapacity: true)
        lock.unlock()
        beginAttempt()
    }

    @MainActor func stop() {
        desired = false
        retryTask?.cancel(); retryTask = nil
        closeAttempt(sendBye: true)
        retryCount = 0
        reconnectPending = false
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
                    guard let self, self.currentID == signal.id else { return }
                    if self.iceRestartPolicy.isPending {
                        self.iceRestartFailureReason = error.localizedDescription
                    } else {
                        self.failAttempt(signal.id, reason: error.localizedDescription)
                    }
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
        guard link.currentTransport == "relay" else { state = .relay; return }
        guard let cipher = link.rtcAudioCipher() else {
            state = .relay
            scheduleRetry()
            return
        }

        let countsAsReconnect = reconnectPending
        reconnectPending = false
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        currentID = id
        offerSent = false
        remoteDescriptionSet = false
        pendingLocalCandidates.removeAll(keepingCapacity: true)
        pendingRemoteCandidates.removeAll(keepingCapacity: true)
        hasBeenHealthy = false
        routeName = "unknown"
        failureReason = nil
        iceRestartTask?.cancel(); iceRestartTask = nil
        iceRestartOfferTask?.cancel(); iceRestartOfferTask = nil
        iceRestartPolicy = RtcIceRestartPolicy()
        iceRestartFailureReason = nil
        state = .connecting
        lock.lock()
        if countsAsReconnect { metrics.rtcReconnects += 1 }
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
        var turnAvailable = false
        if let config {
            do {
                servers = try await WebRtcSupport.fetchTurnServers(config: config, timeoutInterval: 3)
                turnAvailable = true
            } catch {
                ProblemLog.shared.record(.warn, code: "turn.fetch_failed", message: "TURN credentials unavailable; using STUN")
                servers = WebRtcSupport.stunOnlyServers
            }
        } else {
            servers = WebRtcSupport.stunOnlyServers
        }
        // Relay-only without TURN servers would leave no candidates at all, so the override needs TURN.
        let turnOnly = turnAvailable && AppPreferences.useTestRelay && AppPreferences.forceTestRelayTurn
            && AppPreferences.testRelayBaseURL != nil
        if turnOnly { LinkJournal.shared.add("call audio: WebRTC TURN only (forced)") }
        guard isCurrent(id), !Task.isCancelled else { return }

        let peer = WebRtcPeerDelegate(
            iceStateChanged: { [weak self] state in
                let disconnected = state == .disconnected
                let failed = state == .failed
                let closed = state == .closed
                Task { @MainActor [weak self] in
                    self?.iceConnectionStateChanged(id: id, disconnected: disconnected, failed: failed, closed: closed)
                }
            },
            candidateGenerated: { [weak self] candidate in
                let signal = RtcCandidate(sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex,
                                          candidate: candidate.sdp)
                Task { @MainActor [weak self] in self?.candidateGenerated(id: id, candidate: signal) }
            })
        guard let pc = WebRtcSupport.peerConnection(iceServers: servers, policy: turnOnly ? .relay : .all,
                                                    delegate: peer) else {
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
                recordRelayFallbackIfNeeded()
                state = .relay
                if let unhealthyFor = health.unhealthyFor(at: now),
                   unhealthyFor >= RtcRetry.unhealthyTimeoutMilliseconds, !iceRestartPolicy.isPending {
                    if let peerConnection,
                       peerConnection.iceConnectionState == .disconnected ||
                        peerConnection.iceConnectionState == .failed {
                        startIceRestart(id: id)
                    } else {
                        failAttempt(id, reason: "WebRTC audio became unhealthy")
                        return
                    }
                }
            } else if now - startedAt >= RtcRetry.setupTimeoutMilliseconds {
                failAttempt(id, reason: "WebRTC audio did not become healthy within 6 seconds")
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
        } else if !iceRestartPolicy.isPending, !hasBeenHealthy {
            failureReason = "WebRTC data channel closed"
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
            lastRtcAudioReceivedAtValue = now
            pendingRtcFrames[ReceivedFrameKey(frame), default: 0] += 1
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

    @MainActor private func iceConnectionStateChanged(id: String, disconnected: Bool, failed: Bool, closed: Bool) {
        guard isCurrent(id) else { return }
        if disconnected {
            guard hasBeenHealthy else { return }
            startIceRestart(id: id)
        } else if failed {
            if hasBeenHealthy {
                startIceRestart(id: id)
            } else {
                failureReason = "ICE connection failed"
            }
        } else if closed {
            failureReason = "ICE connection closed"
        }
    }

    @MainActor private func startIceRestart(id: String) {
        guard isCurrent(id), let peerConnection else { return }
        let restartStartedAt = Self.monotonicMilliseconds()
        switch iceRestartPolicy.disconnected(at: restartStartedAt) {
        case .wait:
            return
        case .fail:
            failureReason = "ICE connection failed after its restart"
            return
        case .restart:
            break
        }

        iceRestartFailureReason = nil
        let restartDeadline = restartStartedAt + RtcRetry.iceRestartTimeoutMilliseconds
        iceRestartOfferTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.iceRestartOfferTask = nil }
            do {
                self.offerSent = false
                self.remoteDescriptionSet = false
                self.pendingLocalCandidates.removeAll(keepingCapacity: true)
                let offer = try await WebRtcSupport.createOffer(on: peerConnection, iceRestart: true)
                guard self.isCurrent(id), !Task.isCancelled else { return }
                try await WebRtcSupport.setLocalDescription(offer, on: peerConnection)
                guard self.isCurrent(id), !Task.isCancelled else { return }
                let sdp = peerConnection.localDescription?.sdp ?? offer.sdp
                self.link.send(MsgType.rtc, RtcSignal(k: "offer", id: id, sdp: sdp))
                self.lock.lock()
                self.metrics.rtcRestarts += 1
                self.lock.unlock()
                self.offerSent = true
                self.flushLocalCandidates(id: id)
            } catch {
                guard self.isCurrent(id), !Task.isCancelled else { return }
                self.iceRestartFailureReason = error.localizedDescription
            }
        }
        iceRestartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let remaining = max(0, restartDeadline - Self.monotonicMilliseconds())
            if remaining > 0 { try? await Task.sleep(nanoseconds: UInt64(remaining) * 1_000_000) }
            guard !Task.isCancelled, self.isCurrent(id) else { return }
            let now = Self.monotonicMilliseconds()
            guard self.iceRestartPolicy.shouldFail(at: now) else { return }
            self.lock.lock()
            let health = self.sendHealth
            self.lock.unlock()
            self.iceRestartTask = nil
            self.iceRestartOfferTask?.cancel(); self.iceRestartOfferTask = nil
            if health.isHealthy(at: now) {
                self.iceRestartPolicy.recovered()
                self.iceRestartFailureReason = nil
            } else {
                self.failAttempt(id, reason: self.iceRestartFailureReason ??
                                 "ICE restart did not restore healthy audio within 2 seconds")
            }
        }
    }

    @MainActor private func failAttempt(_ id: String, reason: String, sendBye: Bool = true) {
        guard currentID == id else { return }
        recordRelayFallbackIfNeeded()
        LinkJournal.shared.add("call audio: WebRTC path failed: \\(reason)")
        reconnectPending = true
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
            guard self.desired else { return }
            guard self.link.currentTransport == "relay" else { self.state = .relay; return }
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
        iceRestartTask?.cancel(); iceRestartTask = nil
        iceRestartOfferTask?.cancel(); iceRestartOfferTask = nil
        iceRestartPolicy = RtcIceRestartPolicy()
        iceRestartFailureReason = nil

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
