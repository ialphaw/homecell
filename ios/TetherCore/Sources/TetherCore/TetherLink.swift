// The CoreBluetooth central exists on Apple platforms only; everything else in TetherCore builds everywhere.
#if canImport(CoreBluetooth)
import CoreBluetooth
import CryptoKit
import Foundation
import Network

public enum TetherUUID {
    public static let service = CBUUID(string: "5ABF5C3C-2BF1-4B1C-9E8E-5D153F835BD5")
    public static let psm = CBUUID(string: "6C0D1EB1-67F4-4181-9752-9CC90D6EFF88")
    public static let rx = CBUUID(string: "214E1CD9-F397-4A0F-BB6C-ED1D8C7A38A5")
    public static let tx = CBUUID(string: "7BA52139-0888-4234-A49D-0271E0F2A647")
    public static let wake = CBUUID(string: "9A3F1C52-7E0B-4D8A-B1E6-2C5D4F7A8E31")
}

/// Where the link keeps its long-term state (Keychain on iOS, a file for the Mac test tool).
public protocol IdentityStore: AnyObject {
    /// Our static P-256 private key (raw 32 bytes), created on first use.
    func staticKey() -> P256.KeyAgreement.PrivateKey
    var peerKey: Data? { get set }
    var peerName: String? { get set }
    var peripheralID: UUID? { get set }
    var relay: RelayConfig? { get set }
}

public protocol TetherLinkDelegate: AnyObject {
    func link(_ link: TetherLink, didChange state: TetherLink.State)
    func link(_ link: TetherLink, didReceive header: MessageHeader, data: Data)
    func link(_ link: TetherLink, didReceiveAudio frame: AudioFrame)
    func link(_ link: TetherLink, didFail reason: String)
    func link(_ link: TetherLink, relayConnectionChanged connected: Bool)
}

public extension TetherLinkDelegate {
    func link(_ link: TetherLink, relayConnectionChanged connected: Bool) {}
}

public protocol AudioSidePath: AnyObject {
    func trySendAudio(_ frame: AudioFrame) -> Bool
    /// Notifies the side path after the relay copy has been queued on the link.
    func didSendRelayAudio(_ frame: AudioFrame)
    func didDropRelayAudio()
}

public extension AudioSidePath {
    func didSendRelayAudio(_ frame: AudioFrame) {}
    func didDropRelayAudio() {}
}

/// Client side of the Tether link: BLE or relay transport, handshake, sealed records, keepalive and reconnect.
/// All work happens on `queue`; delegate calls arrive on `queue`.
public final class TetherLink: NSObject {
    public enum State: Equatable, Sendable {
        case poweredOff, unauthorized, unpaired, searching, connecting, handshaking
        case connected(transport: String)

        public var isConnected: Bool { if case .connected = self { return true } else { return false } }
    }

    public weak var delegate: TetherLinkDelegate? {
        didSet {
            guard delegate != nil else { return }
            queue.async { [weak self] in
                guard let self, let delegate = self.delegate else { return }
                delegate.link(self, relayConnectionChanged: self.relaySocketOpen)
                delegate.link(self, didChange: self.state)
            }
        }
    }
    public let queue: DispatchQueue
    private let queueContext = DispatchSpecificKey<Bool>()
    public private(set) var state: State = .unpaired { didSet { if state != oldValue { delegate?.link(self, didChange: state) } } }
    public var log: (String) -> Void = { print("[link] \($0)") }
    /// Receives raw relay signaling frames on the link queue.
    public var onRelaySignal: (@Sendable (String) -> Void)?
    public weak var audioSidePath: AudioSidePath?

    private let relaySocketStatusLock = NSLock()
    private var relaySocketOpenSnapshot = false
    private let store: IdentityStore
    private var central: CBCentralManager!
    private let pathMonitor = NWPathMonitor()
    private var relaySocket: URLSessionWebSocketTask?
    private var relaySocketGeneration: UInt64 = 0
    private var relaySocketOpen = false
    private var relayRetryState = RelayFrames.RetryState()
    private var relayRetryItem: DispatchWorkItem?
    private var relayHandshakeItem: DispatchWorkItem?
    private var relayPeerIsUp = false
    private var relaySendsInFlight = 0
    private var relayAudioBacklog = RelayAudioBacklog()
    private var relayAudioFramesInBuffer = 0
    private var relayAppIsActive = false
    private var relayForegroundTimer: DispatchSourceTimer?
    private var relayPathMonitorStarted = false
    private var relayPathSeen = false
    private var relayPathSatisfied = false
    private var relayPathInterface: RelayInterface?

    private enum RelayInterface {
        case wifi, cellular, wiredEthernet, loopback, other
    }
    private var peripheral: CBPeripheral?
    private var pairing: PairingCode?
    /// Other Tether phones nearby that rejected this iPhone: ignored for a while ([ForeignPeripherals], #88).
    private var foreign = ForeignPeripherals()
    /// The characteristics are looked up again for a session kept across a services change (no new setup).
    private var refreshingCharacteristics = false
    /// Rejects seen in the current pairing attempt, and the timer that reports an expired code if no other phone
    /// takes the pairing after the first one refused.
    private var pairingRejects = 0
    private var pairingRejectTimer: DispatchWorkItem?
    private var channel: CBL2CAPChannel?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?
    private var transport = "none"
    private var reader = RecordReader()
    private var outBuffer = Data()
    private var handshake: CentralHandshake?
    private var session: SecureSession?
    private var rtcCipherCache = RtcAudioCipherCache()
    /// When bytes last arrived from the Android phone (a wake checks that the session still answers).
    private var lastReceivedAt = Date.distantPast
    private var keys: SessionKeys?
    /// Request ids, taken from any thread without waiting for the link queue (`send` is called from the main thread,
    /// and a `queue.sync` there waited behind whatever the link queue was doing, e.g. a big sync page).
    private let ids = RequestIds()
    private var keepalive: DispatchSourceTimer?
    private var l2capTimer: DispatchWorkItem?
    /// L2CAP open failed on this connection and the session runs over GATT: [L2capUpgrade] tries L2CAP again.
    private var l2capOpenFailed = false
    private var upgradeTries = 0
    private var upgradeItem: DispatchWorkItem?
    /// A call is up (ringing, dialing, active or held): the session is not restarted to try L2CAP again meanwhile.
    private var callsUp = false
    /// The app tells the link whether any call is up (after every call change), so it never restarts the session to
    /// try L2CAP again during a call.
    public func setCallsUp(_ up: Bool) { queue.async { self.callsUp = up } }
    public func setForeground(_ active: Bool) {
        queue.async {
            self.relayAppIsActive = active
            if active {
                self.startRelayForegroundTimer()
                if let socket = self.relaySocket {
                    self.sendRelayText(RelayFrames.foregroundFrame, to: socket,
                                       generation: self.relaySocketGeneration)
                }
            } else {
                if let socket = self.relaySocket {
                    self.sendRelayText(RelayFrames.backgroundFrame, to: socket,
                                       generation: self.relaySocketGeneration)
                }
                self.stopRelayForegroundTimer()
            }
        }
    }
    private var audioBacklog = 0
    /// Round trip of the last keep-alive ping over the link, in ms (nil until one came back).
    public private(set) var lastRoundTripMs: Int?
    /// Measures the round trip now (call start), without waiting for the 25 s keep-alive.
    public func measureRoundTrip() { queue.async { if self.session != nil { self.sendNow(MsgType.ping, PingBody(ts: Int64(Date().timeIntervalSince1970 * 1000))) } } }

    /// - Parameters:
    ///   - store: Where the link keeps its identity and the paired phone.
    ///   - restoreID: CoreBluetooth state-restoration identifier (iOS background relaunch).
    ///   - queue: The queue all link work and every delegate call runs on.
    public init(store: IdentityStore, restoreID: String? = nil, queue: DispatchQueue = DispatchQueue(label: "tether.link")) {
        self.store = store
        self.queue = queue
        super.init()
        queue.setSpecific(key: queueContext, value: true)
        var opts: [String: Any] = [:]
        if store.relay == nil { opts[CBCentralManagerOptionShowPowerAlertKey] = true }
        #if os(iOS)
        if let restoreID { opts[CBCentralManagerOptionRestoreIdentifierKey] = restoreID }
        #endif
        central = CBCentralManager(delegate: self, queue: queue, options: opts)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.queue.async { [weak self] in self?.relayPathDidChange(path) }
        }
        queue.async { [weak self] in
            guard let self, self.store.relay != nil else { return }
            self.startIfReady()
        }
    }

    deinit {
        pathMonitor.cancel()
        relaySocket?.cancel(with: .goingAway, reason: nil)
    }

    public var isPaired: Bool { store.peerKey != nil }
    public var currentTransport: String? {
        onLinkQueue { state.isConnected ? transport : nil }
    }
    /// Seconds since anything arrived over the relay socket, or nil unless the connected transport is the relay.
    public func relayInboundSilence() -> TimeInterval? {
        onLinkQueue {
            guard state.isConnected, transport == "relay" else { return nil }
            return Date().timeIntervalSince(lastReceivedAt)
        }
    }

    /// Reopens the relay socket from the store's current relay settings (after the relay server changed).
    public func reconnectRelay(_ reason: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.transport == "relay" { self.reconnectRelayImmediately(reason); return }
            guard self.relaySocket != nil || self.relayRetryItem != nil else { return }
            self.log("relay: reconnecting (\(reason))")
            self.cancelRelaySocket()
            self.relayRetryState = RelayFrames.RetryState()
            if self.store.relay != nil, self.isPaired { self.openRelaySocket() }
        }
    }

    /// Replaces the relay socket immediately when the current transport is the relay.
    public func replaceStalledRelay(_ reason: String) {
        queue.async { [weak self] in
            guard let self, self.transport == "relay" else { return }
            self.reconnectRelayImmediately(reason)
        }
    }

    public func rtcAudioCipher() -> RtcAudioCipher? {
        onLinkQueue {
            guard state.isConnected, let session else { return nil }
            return rtcCipherCache.cipher(for: session)
        }
    }

    private func onLinkQueue<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueContext) != nil { return work() }
        return queue.sync(execute: work)
    }

    // MARK: - Public API (any thread)

    public func pair(with code: PairingCode) {
        queue.async {
            self.log("pairing with \(code.deviceName)")
            self.cancelRelaySocket()
            self.relayRetryState = RelayFrames.RetryState()
            self.store.relay = code.relay
            if code.relay == nil { self.stopRelayForegroundTimer() }
            if code.relay != nil { self.central.stopScan() }
            self.pairing = code
            self.foreign.clear()
            self.pairingRejects = 0
            self.pairingRejectTimer?.cancel(); self.pairingRejectTimer = nil
            self.store.peerKey = code.peripheralKey
            self.store.peerName = code.deviceName
            self.store.peripheralID = nil
            self.disconnect(reason: "pairing")
            self.startIfReady()
        }
    }

    public func unpair() {
        queue.async {
            if self.state.isConnected { self.sendNow(MsgType.unpair, Empty()) }
            self.store.relay = nil
            self.relayRetryState = RelayFrames.RetryState()
            self.relayRetryItem?.cancel(); self.relayRetryItem = nil
            self.stopRelayForegroundTimer()
            self.queue.asyncAfter(deadline: .now() + 0.3) {
                self.cancelRelaySocket()
                self.store.peerKey = nil
                self.store.peerName = nil
                self.store.peripheralID = nil
                self.pairing = nil
                self.disconnect(reason: "unpaired")
                self.central.stopScan()
                self.state = .unpaired
            }
        }
    }

    /// Sends a control message; returns the request id (use it to match `re` in replies). `re`: this answers the
    /// Android phone's request with that id (extensions, protocol §7).
    @discardableResult
    public func send<B: Encodable>(_ type: String, _ body: B, expectReply: Bool = false, re: Int? = nil) -> Int {
        let id = ids.next()
        queue.async { self.sendNow(type, body, id: expectReply ? id : nil, re: re) }
        return id
    }

    public func sendAudio(_ frame: AudioFrame) {
        queue.async {
            let sidePath = self.audioSidePath
            if self.transport == "relay" || !self.state.isConnected {
                _ = sidePath?.trySendAudio(frame)
            }
            guard self.state.isConnected, let session = self.session else { return }
            if self.transport == "relay" {
                let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
                if self.relayAudioBacklog.shouldDropNewFrame(at: now) {
                    sidePath?.didDropRelayAudio()
                    return
                }
            } else if self.outBuffer.count > 4096 || self.audioBacklog > 5 {
                return
            }
            guard let r = try? session.seal(channel: Proto.channelAudio, frame.encoded()) else { return }
            self.write(r.encoded(), relayAudioFrames: self.transport == "relay" ? 1 : 0)
            if self.transport == "relay" { sidePath?.didSendRelayAudio(frame) }
        }
    }

    public func deliverSideAudio(_ frame: AudioFrame) {
        queue.async { self.delegate?.link(self, didReceiveAudio: frame) }
    }

    /// Sends a raw text signaling frame over the current relay WebSocket.
    /// Returns false when no open relay socket is available.
    @discardableResult
    public func sendRelaySignal(_ json: String) -> Bool {
        relaySocketStatusLock.lock()
        let connected = relaySocketOpenSnapshot
        relaySocketStatusLock.unlock()
        guard connected else { return false }

        queue.async {
            guard let socket = self.relaySocket, self.relaySocketOpen else { return }
            self.sendRelayText(json, to: socket, generation: self.relaySocketGeneration)
        }
        return true
    }

    // MARK: - Internals

    private func sendNow<B: Encodable>(_ type: String, _ body: B, id: Int? = nil, re: Int? = nil) {
        guard state.isConnected, let session else { return }
        do {
            let data = try Control.encode(type, body, id: id, re: re)
            // A record body holds at most 65534 bytes (seal adds 16): refuse instead of crashing in encoded().
            guard data.count <= 65_000 else { log("send \(type) refused: \(data.count) bytes is over the record limit"); return }
            write(try session.seal(channel: Proto.channelControl, data).encoded())
        } catch {
            log("send \(type) failed: \(error)")
        }
    }

    private static func phase(_ p: CBPeripheral?) -> LinkStart.Phase {
        guard let p else { return .none }
        switch p.state {
        case .connecting: return .connecting
        case .connected: return .connected
        case .disconnecting: return .disconnecting
        default: return .disconnected
        }
    }

    private func startIfReady() {
        if store.relay != nil {
            guard isPaired else { state = .unpaired; return }
            if relaySocket == nil { openRelaySocket() }
            return
        }
        let busy = settingUp || session != nil || handshake != nil || channel != nil || transport != "none"
        switch LinkStart.step(poweredOn: central.state == .poweredOn, paired: isPaired, held: Self.phase(peripheral), sessionOrSetup: busy) {
        case .notReady, .waitForConnect, .keep: return
        case .unpaired: state = .unpaired; return
        case .resume:
            // Restored by iOS (relaunch after suspension/termination) still connected, but our L2CAP
            // channel and session died with the old process: set them up again.
            if let p = peripheral {
                settingUp = true
                log("resuming restored connection")
                state = .connecting
                p.delegate = self
                armSetupWatchdog()
                p.discoverServices([TetherUUID.service])
            }
            return
        case .connect: break
        }
        if let id = store.peripheralID, let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            log("pending connect to known peripheral \(id)")
            connect(p)
        }
        // Scan as well: the identifier changes until bonding, and after a reset of the Android phone's Bluetooth.
        if peripheral == nil || pairing != nil {
            state = .searching
        }
        central.scanForPeripherals(withServices: [TetherUUID.service], options: nil)
    }

    /// The app came to the foreground. Relay sockets with no recent traffic are replaced; for BLE, renew a pending
    /// connect and forget previous back-off so opening the app can relink within seconds.
    public func appBecameActive() {
        queue.async {
            if self.store.relay != nil {
                self.relayRetryState = RelayFrames.foregroundActivated(self.relayRetryState)
                if Date().timeIntervalSince(self.lastReceivedAt) > 30 {
                    self.reconnectRelayImmediately("relay inactive for over 30 s")
                } else if self.relaySocket == nil {
                    self.reconnectRelayImmediately("relay socket missing on app activation")
                } else if self.relayPeerIsUp {
                    self.startRelayHandshakeIfReady()
                }
                return
            }
            self.connectAfreshOnQueue("app active without a session: connecting afresh")
        }
    }

    private func connectAfreshOnQueue(_ why: String) {
        guard isPaired, session == nil, !settingUp else { return }
        log(why)
        failures.removeAll(); retryItem?.cancel(); retryItem = nil
        renewPendingConnect()
        startIfReady()
    }

    /// A connect still pending after 10 s while the app runs is renewed (the timer does not run while suspended).
    private var connectWatchdog: DispatchWorkItem?

    /// didConnect came for the current connect (a nil-error disconnect before it is our own cancellation).
    private var connectedThisAttempt = false

    /// Cancels a pending connect and forgets its peripheral at once (LinkStart.renew): CoreBluetooth may report it as
    /// connecting for a while after the cancel, and a held one made startIfReady wait for a connect that never came.
    /// Its late disconnect (no error, never connected) is recognised as our own cancellation.
    private func renewPendingConnect() {
        let r = LinkStart.renew(Self.phase(peripheral))
        if r.cancel, let p = peripheral { central.cancelPeripheralConnection(p) }
        if r.forget { peripheral = nil; connectedThisAttempt = false }
    }

    private func connect(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        state = .connecting
        if p.state != .connected { connectedThisAttempt = false }
        connectWatchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let cur = self.peripheral, cur.state == .connecting, !self.settingUp, self.session == nil else { return }
            self.log("connect still pending after 10 s: renewing")
            self.renewPendingConnect()
            self.startIfReady()
        }
        connectWatchdog = w
        queue.asyncAfter(deadline: .now() + 10, execute: w)
        // Never times out: iOS keeps it pending until the Android phone is in range, also while we are suspended.
        // No CBConnectPeripheralOptionEnableAutoReconnect: without the isReconnecting delegate variant iOS
        // rejects the connect with "One or more parameters were invalid". Our own retry re-issues connect().
        central.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: false])
    }

    private func disconnect(reason: String) {
        resetSession(reason: reason)
        log("disconnect: \(reason)")
        if let p = peripheral {
            if p.state == .connected { cancelledByUs = p.identifier }   // a connected link reports its end
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
    }

    /// Ends the session (channel, keys, buffers, timers) but not the Bluetooth connection.
    private func resetSession(reason: String) {
        // Link statistics: every session's transport, length and end reason (Link › Link log).
        if let since = sessionSince {
            log("session over \(transport) ended after \(Int(Date().timeIntervalSince(since))) s: \(reason)\(sessionTraffic())")
            sessionSince = nil
        }
        sessionRecordsIn = 0
        sessionRecordsOut = 0
        lastSentAt = nil
        partialSince = nil
        refreshingCharacteristics = false
        keepalive?.cancel(); keepalive = nil
        setupWatchdog?.cancel(); setupWatchdog = nil
        l2capTimer?.cancel(); l2capTimer = nil
        upgradeItem?.cancel(); upgradeItem = nil
        if let ch = channel {
            let i: InputStream? = ch.inputStream, o: OutputStream? = ch.outputStream
            i?.close(); o?.close()
        }
        channel = nil
        session = nil
        rtcCipherCache.reset()
        handshake = nil
        keys = nil
        reader = RecordReader()
        outBuffer = Data()
        relayAudioFramesInBuffer = 0
        relayAudioBacklog.reset()
        audioBacklog = relaySocket == nil ? 0 : relaySendsInFlight * 2
        transport = "none"
        settingUp = false
    }

    /// Sessions restarted in a row on a connection that stayed up (reset when a session comes up).
    private var restartsOnOpenConnection = 0

    private func failAndRetry(_ reason: String) {
        if store.relay != nil && reason.localizedCaseInsensitiveContains("stalled") {
            ProblemLog.shared.record(.warn, code: "relay.stall", message: "relay session recovered after a stall")
        }
        delegate?.link(self, didFail: reason)
        if store.relay != nil {
            let retryAt = recordRelayFailure()
            cancelRelaySocket()
            resetSession(reason: reason)
            state = isPaired ? .searching : .unpaired
            scheduleRelayReconnect(at: retryAt)
            return
        }
        // The session ended but the Bluetooth connection is still up (the Android phone closed the channel, a stalled
        // stream, a protocol error): start a new session on it. Cancelling and connecting again does not work then:
        // iOS does not complete a new connect while an LE link to the Android phone still exists, and that link
        // stays up for tens of seconds (seen 2026-11-22: relinks of 15 s to over a minute). Twice in a row at most.
        if let p = peripheral, p.state == .connected, restartsOnOpenConnection < 2, pairing == nil,
           !reason.hasPrefix("setup timed out"), central.state == .poweredOn {
            restartsOnOpenConnection += 1
            resetSession(reason: reason)
            log("restarting the session on the open connection (\(reason))")
            settingUp = true
            state = .connecting
            p.delegate = self
            armSetupWatchdog()
            p.discoverServices([TetherUUID.service])
            return
        }
        restartsOnOpenConnection = 0
        disconnect(reason: reason)
        reconnectSoon()
    }

    /// Over GATT after a failed L2CAP open: restart the session on this connection later to try L2CAP again, never during
    /// a call ([setCallsUp]); a busy moment waits for the next round without using up a try.
    private func scheduleL2capUpgrade() {
        guard let delay = L2capUpgrade.delay(afterTries: upgradeTries) else { return }
        upgradeItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.transport == "gatt", self.session != nil, let p = self.peripheral, p.state == .connected else { return }
            guard !self.callsUp else { self.scheduleL2capUpgrade(); return }
            self.upgradeTries += 1
            let reason = "trying L2CAP again (this connection fell back to GATT after a failed L2CAP open; try \(self.upgradeTries))"
            self.resetSession(reason: reason)
            self.log("restarting the session on the open connection (\(reason))")
            self.settingUp = true
            self.state = .connecting
            p.delegate = self
            self.armSetupWatchdog()
            p.discoverServices([TetherUUID.service])
        }
        upgradeItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Recent failures, to back off when setup keeps failing instead of looping.
    private var failures: [Date] = []

    /// Re-issues the pending connect right away: a pending connect is the only thing that still works while
    /// iOS keeps the app suspended (timers do not run then, so a timer-only retry could wait minutes for the
    /// next wake-up). After repeated failures a short timer adds a pause before the next attempt.
    private func reconnectSoon() {
        let now = Date()
        let step = ReconnectPolicy.next(failures: failures, now: now)
        failures = step.failures
        if case .atOnce = step.action {
            if let id = store.peripheralID, central.state == .poweredOn, isPaired,
               let p = central.retrievePeripherals(withIdentifiers: [id]).first {
                log("reconnecting at once")
                connect(p)
            }
            scheduleRetry(after: 1)   // also scans, in case the Android phone's identifier changed
        } else {
            // Backing off: no pending connect, but a scan, which iOS keeps running while we are suspended and
            // which wakes us when the Android phone advertises (a timer alone would not run until the app is opened).
            if central.state == .poweredOn, isPaired { central.scanForPeripherals(withServices: [TetherUUID.service], options: nil) }
            if case .backOff(let seconds) = step.action { scheduleRetry(after: seconds) }
        }
    }

    /// Setup (services → PSM → L2CAP → handshake) normally takes well under a second. If it stalls (seen when
    /// the iPhone reconnects while the Android phone still holds the old, dead link), drop it and start over instead of
    /// waiting for iOS's 30 s ATT timeout.
    private var setupWatchdog: DispatchWorkItem?
    private func armSetupWatchdog() {
        setupWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.state.isConnected, self.peripheral?.state == .connected else { return }
            self.failAndRetry("setup timed out")
        }
        setupWatchdog = item
        queue.asyncAfter(deadline: .now() + 12, execute: item)
    }

    /// A relay HELLO or finish that remains unanswered is retried rather than left handshaking indefinitely.
    private func armRelaySetupWatchdog() {
        setupWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.transport == "relay", self.handshake != nil,
                  !self.state.isConnected else { return }
            self.failAndRetry("relay handshake setup timed out")
        }
        setupWatchdog = item
        queue.asyncAfter(deadline: .now() + 12, execute: item)
    }

    /// A pairing attempt the phones refused: stop it and say so.
    private func pairingExpired() {
        pairingRejectTimer?.cancel(); pairingRejectTimer = nil
        delegate?.link(self, didFail: "Pairing code expired. Show a new one on the Android phone.")
        pairing = nil
        store.peerKey = nil
        cancelRelaySocket()
        stopRelayForegroundTimer()
        store.relay = nil
        disconnect(reason: "pairing rejected")
        central.stopScan()
        state = .unpaired
    }

    /// After the first phone refused a pairing (perhaps another Tether phone, #88): if no phone takes the code within
    /// 15 s, the code itself was refused.
    private func armPairingRejectTimer() {
        guard pairingRejectTimer == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pairingRejectTimer = nil
            guard self.pairing != nil, self.session == nil, !self.settingUp else { return }
            self.log("no other phone took the pairing code")
            self.pairingExpired()
        }
        pairingRejectTimer = item
        queue.asyncAfter(deadline: .now() + 15, execute: item)
    }

    /// Exactly one pending retry at a time (stream end + disconnect + errors used to stack several).
    private var retryItem: DispatchWorkItem?
    private func scheduleRetry(after seconds: Double) {
        retryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.retryItem = nil; self?.startIfReady() }
        retryItem = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    /// True from didConnect until the session is up or torn down: blocks a second, overlapping setup.
    private var settingUp = false
    /// Identifier of the peripheral whose connection we cancelled ourselves (its didDisconnect is expected).
    private var cancelledByUs: UUID?

    // MARK: transport

    private func openTransport(_ name: String) {
        transport = name
        reader = RecordReader()
        guard let peerKey = store.peerKey else { failAndRetry("no peer key"); return }
        let hs = CentralHandshake(staticKey: store.staticKey(), peerStatic: peerKey, token: pairing?.token)
        handshake = hs
        state = .handshaking
        if name == "relay" { armRelaySetupWatchdog() }
        write(hs.hello().encoded())
    }

    private func write(_ bytes: Data, relayAudioFrames: Int = 0) {
        sessionRecordsOut += 1
        lastSentAt = Date()
        outBuffer.append(bytes)
        relayAudioFramesInBuffer += relayAudioFrames
        flush()
    }

    private func flush() {
        if let ch = channel {
            let maybeOut: OutputStream? = ch.outputStream
            guard let out = maybeOut else { return }
            while !outBuffer.isEmpty && out.hasSpaceAvailable {
                let n = outBuffer.withUnsafeBytes { out.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: min($0.count, 2048)) }
                if n <= 0 { break }
                outBuffer.removeFirst(n)
            }
        } else if transport == "relay", let socket = relaySocket, !outBuffer.isEmpty {
            let bytes = outBuffer
            outBuffer = Data()
            let audioFrames = relayAudioFramesInBuffer
            relayAudioFramesInBuffer = 0
            let audioSendID = relayAudioBacklog.handedToSocket(
                frameCount: audioFrames,
                at: Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000))
            relaySendsInFlight += 1
            audioBacklog = relaySendsInFlight * 2
            sendRelayBinary(bytes, to: socket, generation: relaySocketGeneration, audioSendID: audioSendID)
        } else if let p = peripheral, let rx = rxChar {
            let chunk = max(20, p.maximumWriteValueLength(for: .withoutResponse))
            while !outBuffer.isEmpty && p.canSendWriteWithoutResponse {
                let n = min(chunk, outBuffer.count)
                p.writeValue(outBuffer.prefix(n), for: rx, type: .withoutResponse)
                outBuffer.removeFirst(n)
            }
        }
        audioBacklog = transport == "relay" ? relaySendsInFlight * 2 : outBuffer.count / 80
    }

    private func received(_ data: Data) {
        lastReceivedAt = Date()
        reader.append(data)
        do {
            while let r = try reader.next() { sessionRecordsIn += 1; try handle(r) }
        } catch {
            failAndRetry("protocol error: \(error)")
            return
        }
        // A record left half received (a lost GATT chunk) never completes: the keep-alive ends such a session.
        partialSince = reader.pendingBytes == 0 ? nil : (partialSince ?? Date())
    }

    /// When the current session started (link statistics) and since when a record has been half received.
    private var sessionSince: Date?
    private var partialSince: Date?
    /// Records of this session each way and when the last one went (logged at its end: which direction went quiet).
    private var sessionRecordsIn = 0
    private var sessionRecordsOut = 0
    private var lastSentAt: Date?

    private func sessionTraffic() -> String {
        func ago(_ d: Date?) -> String { d.map { "\(Int(Date().timeIntervalSince($0))) s ago" } ?? "never" }
        return " [records in \(sessionRecordsIn), out \(sessionRecordsOut); last in \(ago(sessionRecordsIn > 0 ? lastReceivedAt : nil)), last out \(ago(lastSentAt))]"
    }

    private func handle(_ r: Record) throws {
        if let hs = handshake, session == nil {
            if r.kind == RecordKind.reject.rawValue {
                let reason = r.body.first ?? 0
                log("rejected by peripheral: \(reason)")
                if let p = peripheral, ForeignPeripherals.verdict(reason: reason, from: p.identifier, known: store.peripheralID,
                                                                  pairing: pairing != nil, earlierPairingRejects: pairingRejects) == .stranger {
                    // Another Tether phone that does not know this iPhone (#88): leave it alone and keep looking for ours.
                    log("another Tether phone (\(p.identifier)) refused this iPhone: ignored for \(Int(ForeignPeripherals.ignoreFor / 60)) min")
                    foreign.add(p.identifier, now: Date())
                    if pairing != nil { pairingRejects += 1; armPairingRejectTimer() }
                    disconnect(reason: "rejected \(reason) by another phone")
                    state = .searching
                    startIfReady()
                    return
                }
                switch reason {
                case 3 where pairing != nil:
                    // Pairing code expired or already used: stop this pairing attempt.
                    pairingExpired()
                    return
                case 2:
                    // The Android phone does not (currently) accept this iPhone. Keep our keys – the Android phone may only be
                    // busy with a test or restoring – but back off instead of retrying every 2 s.
                    delegate?.link(self, didFail: "The Android phone does not recognise this iPhone. If you unpaired it there, pair again.")
                    if transport == "relay" {
                        retryRelayAfterHandshakeReject(reason: "rejected 2", rejectReason: Int(reason))
                    } else {
                        disconnect(reason: "rejected 2")
                        state = .searching   // waiting to retry, not still handshaking
                        scheduleRetry(after: 60)
                    }
                    return
                case 4:
                    if transport == "relay" {
                        retryRelayAfterHandshakeReject(reason: "peripheral busy", rejectReason: Int(reason))
                    } else {
                        disconnect(reason: "peripheral busy")
                        state = .searching   // waiting to retry, not still handshaking
                        scheduleRetry(after: 5)
                    }
                    return
                default:
                    break
                }
                throw HandshakeError.rejected(reason)
            }
            let (s, fin) = try hs.receive(r)
            keys = hs.keys
            session = s
            write(fin.encoded())
            return
        }
        guard let session, let keys else { return }
        if handshake != nil {
            try CentralHandshake.verifyFinish(session, keys: keys, record: r)
            handshake = nil
            if pairing != nil {
                pairing = nil
                pairingRejectTimer?.cancel(); pairingRejectTimer = nil
                log("paired")
            }
            if let p = peripheral { store.peripheralID = p.identifier }
            if transport != "relay" { central.stopScan() }
            state = .connected(transport: transport)
            if transport == "relay" {
                relayRetryState = RelayFrames.sessionEstablished()
                relayHandshakeItem?.cancel(); relayHandshakeItem = nil
            }
            sessionSince = Date()
            restartsOnOpenConnection = 0
            log("session up over \(transport)")
            if transport == "l2cap" { l2capOpenFailed = false; upgradeTries = 0 } else if l2capOpenFailed { scheduleL2capUpgrade() }
            settingUp = false
            setupWatchdog?.cancel(); setupWatchdog = nil
            failures.removeAll()
            retryItem?.cancel(); retryItem = nil
            startKeepalive()
            return
        }
        let (ch, payload) = try session.open(r)
        switch ch {
        case Proto.channelControl:
            let h = try Control.header(payload)
            if h.t == MsgType.ping {
                if let b = try? Control.body(PingBody.self, from: payload) { sendNow(MsgType.pong, b, re: h.id) }
            } else if h.t == MsgType.pong, let b = try? Control.body(PingBody.self, from: payload) {
                // Our own keep-alive ping came back: the link's control round trip (call statistics).
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                if now >= b.ts && now - b.ts < 30_000 { lastRoundTripMs = Int(now - b.ts) }
            }
            delegate?.link(self, didReceive: h, data: payload)
        case Proto.channelAudio:
            if let f = AudioFrame.parse(payload) { delegate?.link(self, didReceiveAudio: f) }
        default:
            break
        }
    }

    /**
     * The Android phone woke this app (a call, a text, 15 min of silence, or it has no session with us). Answer at
     * once: the phone closes a session that stays silent after a wake. With no session, or a session that does not
     * answer within [WakeCheck.answerSeconds], start a new one on the open connection: a suspended app is not told
     * that the channel closed (2026-11-25: 21 minutes without a session until the app was opened).
     */
    private func wokenByPhone() {
        let now = Date()
        switch WakeCheck.onWake(hasSession: session != nil, settingUp: settingUp) {
        case .answer:
            sendNow(MsgType.ping, PingBody(ts: Int64(now.timeIntervalSince1970 * 1000)))
            queue.asyncAfter(deadline: .now() + WakeCheck.answerSeconds) { [weak self] in
                guard let self, self.session != nil else { return }
                if WakeCheck.stale(lastReceived: self.lastReceivedAt, wokenAt: now) {
                    self.log("woken by the Android phone, but the session does not answer: starting a new one")
                    self.failAndRetry("no answer after a wake")
                }
            }
        case .newSession:
            log("woken by the Android phone without a session: setting one up")
            if let p = peripheral, p.state == .connected { failAndRetry("woken without a session") } else { reconnectSoon() }
        case .ignore:
            break
        }
    }

    private func handleRelayText(_ text: String) {
        guard store.relay != nil, isPaired else { return }
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["t"] as? String == "sig" {
            onRelaySignal?(text)
            return
        }
        switch RelayFrames.parse(text) {
        case .peer(up: true):
            relayPeerIsUp = true
            if handshake != nil, transport == "relay" {
                _ = recordRelayFailure()
                resetSession(reason: "relay peer restarted during handshake")
            } else if session != nil || handshake != nil {
                resetSession(reason: "relay peer restarted")
            }
            startRelayHandshakeIfReady()
        case .peer(up: false):
            if handshake != nil, transport == "relay" { _ = recordRelayFailure() }
            relayPeerIsUp = false
            relayHandshakeItem?.cancel(); relayHandshakeItem = nil
            resetSession(reason: "relay peer disconnected")
            state = .searching
        case .pong, .ignored:
            break
        }
    }

    private func startRelayHandshakeIfReady() {
        guard store.relay != nil, isPaired, relayPeerIsUp, relaySocket != nil,
              session == nil, handshake == nil else { return }
        relayHandshakeItem?.cancel(); relayHandshakeItem = nil
        let delay = relayRetryState.notBefore.timeIntervalSinceNow
        guard delay > 0 else {
            openTransport("relay")
            return
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.relayHandshakeItem = nil
            guard self.store.relay != nil, self.isPaired, self.relayPeerIsUp,
                  self.relaySocket != nil, self.session == nil, self.handshake == nil else { return }
            if self.relayRetryState.notBefore > Date() {
                self.startRelayHandshakeIfReady()
            } else {
                self.openTransport("relay")
            }
        }
        relayHandshakeItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func setRelaySocketOpen(_ open: Bool) {
        relaySocketStatusLock.lock()
        relaySocketOpenSnapshot = open
        relaySocketStatusLock.unlock()
        guard relaySocketOpen != open else { return }
        relaySocketOpen = open
        delegate?.link(self, relayConnectionChanged: open)
    }

    private func openRelaySocket() {
        guard let config = store.relay, isPaired else { return }
        startRelayPathMonitorIfNeeded()
        relayRetryItem?.cancel(); relayRetryItem = nil
        relayHandshakeItem?.cancel(); relayHandshakeItem = nil
        relayPeerIsUp = false
        guard let url = config.webSocketURL else {
            ProblemLog.shared.record(.error, code: "relay.connect_failed", message: "relay WebSocket URL is invalid")
            delegate?.link(self, didFail: "invalid relay WebSocket URL")
            state = .searching
            scheduleRelayReconnect(at: recordRelayFailure())
            return
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(config.clientSecret)", forHTTPHeaderField: "Authorization")
        let socket = RelayPinning.session(pin: config.certPin).webSocketTask(with: request)
        relaySocketGeneration &+= 1
        let generation = relaySocketGeneration
        relaySocket = socket
        setRelaySocketOpen(false)
        relaySendsInFlight = 0
        relayAudioBacklog.reset()
        relayAudioFramesInBuffer = 0
        audioBacklog = 0
        state = .searching
        if relayAppIsActive { startRelayForegroundTimer() }
        socket.resume()
        receiveRelayMessage(from: socket, generation: generation)
        if relayAppIsActive {
            sendRelayText(RelayFrames.foregroundFrame, to: socket, generation: generation)
        }
    }

    private func receiveRelayMessage(from socket: URLSessionWebSocketTask, generation: UInt64) {
        socket.receive { [weak self] result in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.isCurrentRelaySocket(socket, generation: generation) else { return }
                switch result {
                case .success(.string(let text)):
                    self.lastReceivedAt = Date()
                    self.setRelaySocketOpen(true)
                    self.handleRelayText(text)
                case .success(.data(let data)):
                    self.lastReceivedAt = Date()
                    self.setRelaySocketOpen(true)
                    self.received(data)
                case .failure(let error):
                    self.relaySocketEnded(socket, generation: generation,
                                          reason: "relay receive failed: \(error.localizedDescription)")
                    return
                @unknown default:
                    self.relaySocketEnded(socket, generation: generation, reason: "unknown relay message")
                    return
                }
                if self.isCurrentRelaySocket(socket, generation: generation) {
                    self.receiveRelayMessage(from: socket, generation: generation)
                }
            }
        }
    }

    private func sendRelayText(_ text: String, to socket: URLSessionWebSocketTask, generation: UInt64) {
        socket.send(.string(text)) { [weak self] error in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.isCurrentRelaySocket(socket, generation: generation) else { return }
                if let error {
                    self.relaySocketEnded(socket, generation: generation,
                                          reason: "relay send failed: \(error.localizedDescription)")
                } else {
                    self.setRelaySocketOpen(true)
                }
            }
        }
    }

    private func sendRelayBinary(_ bytes: Data, to socket: URLSessionWebSocketTask, generation: UInt64,
                                 audioSendID: UInt64?) {
        socket.send(.data(bytes)) { [weak self] error in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, self.isCurrentRelaySocket(socket, generation: generation) else { return }
                self.relaySendsInFlight = max(0, self.relaySendsInFlight - 1)
                if let audioSendID { self.relayAudioBacklog.sendCompleted(audioSendID) }
                self.audioBacklog = self.relaySendsInFlight * 2
                if let error {
                    self.relaySocketEnded(socket, generation: generation,
                                          reason: "relay send failed: \(error.localizedDescription)")
                } else {
                    self.setRelaySocketOpen(true)
                }
            }
        }
    }

    private func isCurrentRelaySocket(_ socket: URLSessionWebSocketTask, generation: UInt64) -> Bool {
        relaySocket === socket && relaySocketGeneration == generation
    }

    private func cancelRelaySocket() {
        relayRetryItem?.cancel(); relayRetryItem = nil
        relayHandshakeItem?.cancel(); relayHandshakeItem = nil
        relayPeerIsUp = false
        let oldSocket = relaySocket
        relaySocket = nil
        relaySocketGeneration &+= 1
        setRelaySocketOpen(false)
        relaySendsInFlight = 0
        relayAudioBacklog.reset()
        relayAudioFramesInBuffer = 0
        audioBacklog = 0
        oldSocket?.cancel(with: .goingAway, reason: nil)
    }

    private func recordRelayFailure(rejectReason: Int? = nil) -> Date {
        relayRetryState = RelayFrames.retryAfterFailure(relayRetryState, at: Date(), rejectReason: rejectReason)
        return relayRetryState.notBefore
    }

    private func retryRelayAfterHandshakeReject(reason: String, rejectReason: Int) {
        _ = recordRelayFailure(rejectReason: rejectReason)
        relayPeerIsUp = false
        relayHandshakeItem?.cancel(); relayHandshakeItem = nil
        resetSession(reason: reason)
        state = isPaired ? .searching : .unpaired
    }

    private func relaySocketEnded(_ socket: URLSessionWebSocketTask, generation: UInt64, reason: String) {
        guard isCurrentRelaySocket(socket, generation: generation) else { return }
        let status = (socket.response as? HTTPURLResponse)?.statusCode
        if status == 401 || reason.contains("401") {
            ProblemLog.shared.record(.error, code: "relay.auth", message: "relay rejected client credentials")
        } else {
            ProblemLog.shared.record(.error, code: "relay.connect_failed", message: "relay WebSocket connection failed")
        }
        let retryAt = recordRelayFailure()
        relayHandshakeItem?.cancel(); relayHandshakeItem = nil
        relayPeerIsUp = false
        relaySocket = nil
        relaySocketGeneration &+= 1
        setRelaySocketOpen(false)
        relaySendsInFlight = 0
        relayAudioBacklog.reset()
        relayAudioFramesInBuffer = 0
        audioBacklog = 0
        socket.cancel(with: .goingAway, reason: nil)
        resetSession(reason: reason)
        delegate?.link(self, didFail: reason)
        state = isPaired ? .searching : .unpaired
        scheduleRelayReconnect(at: retryAt)
    }

    private func scheduleRelayReconnect(at deadline: Date) {
        guard store.relay != nil, isPaired else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.relayRetryItem = nil
            guard self.store.relay != nil, self.isPaired, self.relaySocket == nil else { return }
            self.openRelaySocket()
        }
        relayRetryItem?.cancel()
        relayRetryItem = item
        queue.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: item)
    }

    private func reconnectRelayImmediately(_ reason: String) {
        if reason.localizedCaseInsensitiveContains("stalled") {
            ProblemLog.shared.record(.warn, code: "relay.stall", message: "relay session recovered after a stall")
        }
        relayRetryItem?.cancel(); relayRetryItem = nil
        if transport == "relay", handshake != nil { _ = recordRelayFailure() }
        resetSession(reason: reason)
        cancelRelaySocket()
        state = isPaired ? .searching : .unpaired
        if store.relay != nil, isPaired { openRelaySocket() }
    }

    private func startRelayForegroundTimer() {
        stopRelayForegroundTimer()
        guard relayAppIsActive, store.relay != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self, self.relayAppIsActive, self.store.relay != nil,
                  let socket = self.relaySocket else { return }
            self.sendRelayText(RelayFrames.foregroundFrame, to: socket,
                               generation: self.relaySocketGeneration)
        }
        timer.resume()
        relayForegroundTimer = timer
    }

    private func stopRelayForegroundTimer() {
        relayForegroundTimer?.cancel()
        relayForegroundTimer = nil
    }

    private func startRelayPathMonitorIfNeeded() {
        guard !relayPathMonitorStarted else { return }
        relayPathMonitorStarted = true
        pathMonitor.start(queue: queue)
    }

    private func relayPathDidChange(_ path: NWPath) {
        let interface: RelayInterface
        if path.usesInterfaceType(.wifi) { interface = .wifi }
        else if path.usesInterfaceType(.cellular) { interface = .cellular }
        else if path.usesInterfaceType(.wiredEthernet) { interface = .wiredEthernet }
        else if path.usesInterfaceType(.loopback) { interface = .loopback }
        else { interface = .other }

        let satisfied = path.status == .satisfied
        let hadUpdate = relayPathSeen
        let interfaceChanged = hadUpdate && relayPathInterface != interface
        let becameSatisfied = hadUpdate && !relayPathSatisfied && satisfied
        relayPathSeen = true
        relayPathSatisfied = satisfied
        relayPathInterface = interface
        guard store.relay != nil, satisfied, isPaired else { return }

        if relaySocket == nil {
            relayRetryItem?.cancel(); relayRetryItem = nil
            openRelaySocket()
        } else if hadUpdate && (interfaceChanged || becameSatisfied || !relaySocketOpen) {
            reconnectRelayImmediately("relay network path changed")
        }
    }

    private func startKeepalive() {
        keepalive?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 25, repeating: 25)
        // Suspended apps don't run this timer; relay activation replaces stale sockets when the app wakes.
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.transport == "relay", Date().timeIntervalSince(self.lastReceivedAt) > 60 {
                self.failAndRetry("relay stalled")
                return
            }
            if let p = self.partialSince, Date().timeIntervalSince(p) > 10 { self.failAndRetry("stream stalled mid-record"); return }
            self.sendNow(MsgType.ping, PingBody(ts: Int64(Date().timeIntervalSince1970 * 1000)))
        }
        t.resume()
        keepalive = t
    }
}

extension TetherLink: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if store.relay != nil { return }
        switch central.state {
        case .poweredOn: startIfReady()
        case .unauthorized: state = .unauthorized
        default:
            disconnect(reason: "bluetooth \(central.state.rawValue)")
            state = .poweredOff
        }
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard store.relay == nil else { return }
        if let ps = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let p = ps.first {
            log("restored peripheral \(p.identifier) state \(p.state.rawValue)")
            peripheral = p
            p.delegate = self
            connectedThisAttempt = p.state == .connected
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard store.relay == nil, isPaired else { return }
        if foreign.ignores(p.identifier, now: Date()) { return }
        if let cur = peripheral {
            if cur.state == .connected || cur.identifier == p.identifier && cur.state == .connecting { return }
            // The pending connect targets a stale identifier (Android phone Bluetooth reset / new address): switch.
            if cur.state == .connecting { central.cancelPeripheralConnection(cur) }
        }
        log("discovered \(p.identifier) rssi \(RSSI)")
        central.stopScan()
        connect(p)
    }

    public func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        if store.relay != nil {
            central.cancelPeripheralConnection(p)
            return
        }
        connectWatchdog?.cancel(); connectWatchdog = nil
        connectedThisAttempt = true
        l2capOpenFailed = false; upgradeTries = 0
        log("connected \(p.identifier)")
        cancelledByUs = nil
        state = .connecting
        if settingUp { return }
        settingUp = true
        armSetupWatchdog()
        p.discoverServices([TetherUUID.service])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        failAndRetry("connect failed: \(Self.describe(error))")
    }

    /// CoreBluetooth error with its code (CBError 6 = connection timeout / supervision timeout, 7 = peripheral
    /// disconnected, 14 = peer removed pairing info, 15 = encryption timed out…), for the link log.
    static func describe(_ error: Error?) -> String {
        guard let e = error as NSError? else { return "-" }
        return "\(e.domain) \(e.code): \(e.localizedDescription)"
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if store.relay != nil { return }
        // The disconnect we caused ourselves (failAndRetry already reconnected): not a second failure.
        if cancelledByUs == p.identifier { cancelledByUs = nil; log("disconnected (by us)"); return }
        // A connect that never connected and ends without an error was cancelled by us (opening the app, the connect
        // watchdog): not a failure. Treating it as one tore down the connect that replaced it and, after three, put
        // the app into back-off right when it should connect (seen 2026-11-22 after closing and reopening the app).
        if error == nil && !connectedThisAttempt { log("pending connect cancelled"); return }
        guard p == peripheral || peripheral == nil else { return }
        log("disconnected: \(Self.describe(error))")
        disconnect(reason: "peripheral disconnected")
        state = isPaired ? .searching : .unpaired
        reconnectSoon()
    }
}

extension TetherLink: CBPeripheralDelegate {
    /// The Android phone changed its GATT database (Tether's service restarted): if we were still setting up, look again.
    public func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == TetherUUID.service }) else { return }
        log("Android phone services changed")
        switch ServicesChanged.action(settingUp: settingUp && channel == nil, hasSession: session != nil, transport: transport) {
        case .rediscover:
            p.discoverServices([TetherUUID.service])
        case .checkSession:
            // Another app on the Android phone may have changed its GATT services; Tether restarting there closes the
            // L2CAP channel too, but a suspended app is not told (2026-11-25: 21 minutes without a session). Ask the
            // session to answer, as after a wake, and look the characteristics up again for the wake notification.
            let now = Date()
            refreshingCharacteristics = true
            p.discoverServices([TetherUUID.service])
            sendNow(MsgType.ping, PingBody(ts: Int64(now.timeIntervalSince1970 * 1000)))
            queue.asyncAfter(deadline: .now() + WakeCheck.answerSeconds) { [weak self] in
                guard let self, self.session != nil, self.transport == "l2cap" else { return }
                if WakeCheck.stale(lastReceived: self.lastReceivedAt, wokenAt: now) {
                    self.failAndRetry("Android phone services changed")
                } else {
                    self.log("the session still answers after the services change: kept")
                }
            }
        case .restart:
            // A GATT session uses the handles that changed; Tether restarted on the Android phone (an update): new session.
            failAndRetry("Android phone services changed")
        case .ignore:
            break
        }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == TetherUUID.service }) else {
            if refreshingCharacteristics { refreshingCharacteristics = false; return }   // the session check decides
            failAndRetry("service not found"); return
        }
        p.discoverCharacteristics([TetherUUID.psm, TetherUUID.rx, TetherUUID.tx, TetherUUID.wake], for: s)
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        if refreshingCharacteristics {
            // An L2CAP session kept across a services change: new handles for the wake notification, no new setup.
            refreshingCharacteristics = false
            for c in s.characteristics ?? [] {
                switch c.uuid {
                case TetherUUID.rx: rxChar = c
                case TetherUUID.tx: txChar = c
                case TetherUUID.wake: p.setNotifyValue(true, for: c)
                default: break
                }
            }
            return
        }
        for c in s.characteristics ?? [] {
            switch c.uuid {
            // Nothing here needs link encryption: Tether's own pairing secures the link, never a Bluetooth bond.
            case TetherUUID.psm: p.readValue(for: c)
            case TetherUUID.rx: rxChar = c
            case TetherUUID.tx: txChar = c
            case TetherUUID.wake: p.setNotifyValue(true, for: c) // notifications wake us when suspended
            default: break
            }
        }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == TetherUUID.psm {
            guard error == nil, let v = c.value, v.count >= 2 else {
                // No L2CAP without the PSM, but the link does not need it: an Android phone build that still asks for
                // encryption, a broken bond left by Bluetooth tethering ("insufficient encryption key size"), or a
                // GATT connection over the classic link all still work over the GATT transport.
                startGattFallback("PSM read failed: \(error?.localizedDescription ?? "empty")")
                if channel == nil, transport == "none", txChar == nil || rxChar == nil {
                    failAndRetry("PSM read failed: \(error?.localizedDescription ?? "empty")")
                }
                return
            }
            let psm = CBL2CAPPSM(UInt16(v[v.startIndex]) | UInt16(v[v.startIndex + 1]) << 8)
            log("opening L2CAP psm \(psm)")
            p.openL2CAPChannel(psm)
            let fallback = DispatchWorkItem { [weak self] in self?.startGattFallback("L2CAP timeout") }
            l2capTimer = fallback
            queue.asyncAfter(deadline: .now() + 6, execute: fallback)
        } else if c.uuid == TetherUUID.tx, let v = c.value {
            received(v)
        } else if c.uuid == TetherUUID.wake {
            wokenByPhone()
        }
    }

    public func peripheral(_ p: CBPeripheral, didOpen ch: CBL2CAPChannel?, error: Error?) {
        l2capTimer?.cancel(); l2capTimer = nil
        if channel != nil || transport != "none" {
            // Late or duplicate channel (e.g. GATT fallback already running): never restart a live session.
            let i: InputStream? = ch?.inputStream, o: OutputStream? = ch?.outputStream
            i?.close(); o?.close()
            return
        }
        guard let ch, error == nil else {
            startGattFallback("L2CAP open failed: \(error?.localizedDescription ?? "?")"); return
        }
        // The stream properties are optional in some SDKs; bind them through optionals.
        let maybeIn: InputStream? = ch.inputStream, maybeOut: OutputStream? = ch.outputStream
        guard let input = maybeIn, let output = maybeOut else { startGattFallback("L2CAP without streams"); return }
        channel = ch
        input.delegate = self
        output.delegate = self
        CFReadStreamSetDispatchQueue(input as CFReadStream, queue)
        CFWriteStreamSetDispatchQueue(output as CFWriteStream, queue)
        input.open()
        output.open()
        openTransport("l2cap")
    }

    private func startGattFallback(_ why: String) {
        guard channel == nil, transport == "none", let p = peripheral, let tx = txChar, rxChar != nil else { return }
        log("GATT fallback: \(why)")
        if L2capUpgrade.worthRetrying(why) { l2capOpenFailed = true }
        p.setNotifyValue(true, for: tx)
    }

    public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        if c.uuid == TetherUUID.tx, c.isNotifying, channel == nil, transport == "none" { openTransport("gatt") }
    }

    public func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { flush() }
}

extension TetherLink: StreamDelegate {
    public func stream(_ s: Stream, handle event: Stream.Event) {
        switch event {
        case .hasBytesAvailable:
            guard let input = s as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            while input.hasBytesAvailable {
                let n = input.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                received(Data(buf[0..<n]))
            }
        case .hasSpaceAvailable:
            flush()
        case .errorOccurred, .endEncountered:
            // Only the current channel's streams count (both of them report the end; a closed channel's late events
            // must not end the session that replaced it).
            guard let ch = channel, s === (ch.inputStream as Stream?) || s === (ch.outputStream as Stream?) else { return }
            failAndRetry("L2CAP stream ended")
        default:
            break
        }
    }
}

#endif
