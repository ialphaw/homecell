import Foundation

/// A counter shared across threads under an unfair lock held for one increment.
final class RequestIds: @unchecked Sendable {
    private let lock = UnfairLock()
    private var last = 1
    func next() -> Int { lock.lock(); defer { lock.unlock() }; last += 1; return last }
}

/// When to try the link again after a failure (pure, for tests): the failures of the last minute decide. Up to three
/// reconnect at once (a pending connect, plus a scan after 1 s); more back off 2 s per failure, at most 30 s.
enum ReconnectPolicy {
    enum Action: Equatable { case atOnce, backOff(Double) }
    static let window: TimeInterval = 60
    static func next(failures: [Date], now: Date) -> (failures: [Date], action: Action) {
        let recent = failures.filter { now.timeIntervalSince($0) < window } + [now]
        return (recent, recent.count <= 3 ? .atOnce : .backOff(Double(min(30, 2 * recent.count))))
    }
}

/// A session that fell back to GATT because *opening* L2CAP failed (not because the phone has no L2CAP) tries L2CAP
/// again on the same connection while no call is up (pure, for tests). On 2026-11-30 an open right after the Android
/// app restarted failed ("No such L2CAP connection"); the link then stayed on GATT for 50 minutes and a call over it
/// broke twice (`authFailed`), while L2CAP worked again on the next connection.
enum L2capUpgrade {
    /// Fallback reasons after which L2CAP may work later (the phone listens, the open just failed).
    static func worthRetrying(_ why: String) -> Bool { why.hasPrefix("L2CAP open failed") || why.hasPrefix("L2CAP timeout") }
    /// Wait before try [tries] (0-based) on this connection: 1, 2, 5 minutes, then no more.
    static func delay(afterTries tries: Int) -> TimeInterval? { [60, 120, 300].indices.contains(tries) ? [60, 120, 300][tries] : nil }
}

/// Other Android phones running Tether nearby (pure, for tests). The iPhone connects to any phone that advertises the
/// Tether service; one that does not know this iPhone answers the handshake with a reject (2: unknown device, or 3 while
/// pairing: no pairing window open). Such a phone is left alone for a while, so the link keeps its pending connect to
/// the paired phone instead of cancelling it for the stranger again and again (#88: "Pairing code expired" while it had
/// not, and "Out of reach" after every call or app start while another Tether phone was in range).
struct ForeignPeripherals {
    /// How long a phone that rejected this iPhone is ignored.
    static let ignoreFor: TimeInterval = 600
    private var until: [UUID: Date] = [:]

    /// Marks [id] as a phone that rejected this iPhone.
    mutating func add(_ id: UUID, now: Date) { until[id] = now.addingTimeInterval(Self.ignoreFor) }
    /// True while [id] is ignored.
    mutating func ignores(_ id: UUID, now: Date) -> Bool {
        until = until.filter { $0.value > now }
        return until[id] != nil
    }
    /// Forgets every entry (a new pairing: the user may have just opened a pairing window on that phone).
    mutating func clear() { until.removeAll() }

    /// What a reject means here: a stranger (ignore it, keep looking), or the paired phone itself (report it).
    /// - Parameters:
    ///   - reason: The reject's code (2 unknown device, 3 pairing closed).
    ///   - from: The rejecting peripheral; `known`: the paired phone's identifier, nil while pairing or not yet known.
    ///   - pairing: A pairing attempt is running; `earlierPairingRejects`: rejects already seen in this attempt.
    enum Verdict: Equatable { case stranger, report }
    static func verdict(reason: UInt8, from: UUID, known: UUID?, pairing: Bool, earlierPairingRejects: Int) -> Verdict {
        switch reason {
        // While pairing, the first phone that refuses may be another Tether phone; a second refusal (the code really
        // expired, or the only phone in range refused twice) is reported.
        case 3 where pairing: return earlierPairingRejects == 0 ? .stranger : .report
        // Not the phone this iPhone last had a session with: another Tether phone nearby.
        case 2 where !pairing: return known != nil && known != from ? .stranger : .report
        default: return .report
        }
    }
}

/// What `TetherLink.startIfReady` does with the peripheral it holds (pure, without CoreBluetooth, for tests).
enum LinkStart {
    /// The held peripheral's connection state (`none`: the link holds no peripheral).
    enum Phase: Equatable { case none, disconnected, connecting, connected, disconnecting }

    enum Step: Equatable {
        /// Bluetooth is off or not authorised yet.
        case notReady
        /// Nothing paired.
        case unpaired
        /// A connect is pending: leave it, iOS completes it when the Android phone is in range (also while suspended).
        case waitForConnect
        /// Connected (restored by iOS after a relaunch) but without a session: set one up on this connection.
        case resume
        /// Connected, with a session up or being set up: nothing to do.
        case keep
        /// Connect to the known peripheral (if any) and scan.
        case connect
    }

    static func step(poweredOn: Bool, paired: Bool, held: Phase, sessionOrSetup: Bool) -> Step {
        guard poweredOn else { return .notReady }
        guard paired else { return .unpaired }
        switch held {
        case .connecting: return .waitForConnect
        case .connected: return sessionOrSetup ? .keep : .resume
        case .none, .disconnected, .disconnecting: return .connect
        }
    }

    /// Renewing a pending connect (opening the app, the 10 s connect watchdog): whether to cancel it, and whether the
    /// link forgets the peripheral before starting again. It must forget it at once: CoreBluetooth reports a cancelled
    /// connect as still `connecting` for a while, and `step` then waited for a connect that would never complete, so the
    /// link never reconnected (#15). A connected peripheral is never renewed.
    static func renew(_ held: Phase) -> (cancel: Bool, forget: Bool) {
        switch held {
        case .connecting: return (true, true)
        case .connected: return (false, false)
        case .none, .disconnected, .disconnecting: return (false, true)
        }
    }
}

/// What the iPhone does when the Android phone's GATT services change (pure, for tests). Android sends "services
/// changed" whenever any app on it adds or removes a GATT service, not only when Tether restarts; the owner's iPhone
/// restarted a working L2CAP session for it four times in two days (2026-12-04/05), which in a call cuts the audio.
/// An L2CAP session does not use the GATT handles: it is asked to answer (as after a wake) and kept if it does, and
/// the characteristics are looked up again for the wake notification. A GATT session needs the new handles: it restarts.
public enum ServicesChanged {
    public enum Action: Equatable {
        /// Setting up and not linked yet: discover the service again.
        case rediscover
        /// An L2CAP session: ping it, keep it when it answers, refresh the characteristics.
        case checkSession
        /// Anything else (a GATT session): start a new session.
        case restart
        /// Nothing to do.
        case ignore
    }

    public static func action(settingUp: Bool, hasSession: Bool, transport: String) -> Action {
        if settingUp && transport == "none" { return .rediscover }
        if hasSession && transport == "l2cap" { return .checkSession }
        if hasSession || transport != "none" { return .restart }
        return .ignore
    }
}

/// What the iPhone does when the Android phone's wake notification arrives (TetherLink.wokenByPhone). Pure.
public enum WakeCheck {
    public enum Action: Equatable { case answer, newSession, ignore }
    /// Seconds the session has to answer the ping sent on a wake (iOS gives a woken app about 10 s).
    public static let answerSeconds: Double = 4

    public static func onWake(hasSession: Bool, settingUp: Bool) -> Action {
        if settingUp { return .ignore }
        return hasSession ? .answer : .newSession
    }

    /// The session did not answer: nothing arrived since the wake.
    public static func stale(lastReceived: Date, wokenAt: Date) -> Bool { lastReceived < wokenAt }
}

/// A compact, transport-independent reading of the iPhone-to-Android link.
public struct LinkQuality: Equatable, Sendable {
    public enum Transport: Equatable, Sendable { case bluetooth, relay }
    public enum Path: Equatable, Sendable { case webrtc, relay }
    public enum Label: String, Equatable, Sendable {
        case excellent = "Excellent"
        case good = "Good"
        case fair = "Fair"
        case poor = "Poor"
        case noConnection = "No connection"
    }

    public let transport: Transport?
    public let path: Path
    public let bars: Int
    public let label: Label

    /// Worth telling the user during a call (fair or poor); a lost link is "Reconnecting…" instead.
    public var isWeak: Bool { label == .fair || label == .poor }

    private init(transport: Transport?, path: Path, bars: Int, label: Label) {
        self.transport = transport
        self.path = path
        self.bars = bars
        self.label = label
    }

    public static func evaluate(
        transport: Transport?,
        path: Path,
        lastRoundTripMs: Double?,
        recentLossFraction: Double,
        recentWorstGapMs: Double?
    ) -> LinkQuality {
        guard let transport else {
            return LinkQuality(transport: nil, path: path, bars: 0, label: .noConnection)
        }

        let bars: Int
        if transport == .bluetooth && recentLossFraction == 0 {
            bars = 4
        } else if let lastRoundTripMs, lastRoundTripMs < 150, recentLossFraction < 0.02 {
            bars = 4
        } else if let lastRoundTripMs, lastRoundTripMs < 300, recentLossFraction < 0.05 {
            bars = 3
        } else if let lastRoundTripMs, lastRoundTripMs < 600, recentLossFraction < 0.10 {
            bars = 2
        } else if lastRoundTripMs == nil {
            // Not measured yet (the first keep-alive is up to 25 s away): judged by loss alone, not "poor".
            bars = recentLossFraction < 0.05 ? 3 : recentLossFraction < 0.10 ? 2 : 1
        } else {
            bars = 1
        }

        let cappedBars = recentWorstGapMs.map { $0 > 1_500 ? min(bars, 2) : bars } ?? bars
        let label: Label
        switch cappedBars {
        case 4: label = .excellent
        case 3: label = .good
        case 2: label = .fair
        default: label = .poor
        }
        return LinkQuality(transport: transport, path: path, bars: cappedBars, label: label)
    }
}
