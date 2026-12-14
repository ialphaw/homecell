import Foundation
import XCTest
@testable import TetherCore

/// The link's retry rules: opening the app after a failure must link within seconds, and a link that keeps failing
/// must back off instead of looping.
final class LinkPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testFirstThreeFailuresReconnectAtOnce() {
        var f: [Date] = []
        for i in 0..<3 {
            let s = ReconnectPolicy.next(failures: f, now: t0.addingTimeInterval(Double(i)))
            XCTAssertEqual(s.action, .atOnce, "failure \(i + 1)")
            f = s.failures
        }
        XCTAssertEqual(f.count, 3)
    }

    func testBackOffGrowsAndIsCapped() {
        var f: [Date] = [], actions: [ReconnectPolicy.Action] = []
        for i in 0..<20 {
            let s = ReconnectPolicy.next(failures: f, now: t0.addingTimeInterval(Double(i)))
            f = s.failures; actions.append(s.action)
        }
        XCTAssertEqual(Array(actions[3...6]), [.backOff(8), .backOff(10), .backOff(12), .backOff(14)])
        XCTAssertEqual(actions.last, .backOff(30))
        for case .backOff(let s) in actions { XCTAssertLessThanOrEqual(s, 30) }
    }

    /// Failures older than a minute are forgotten: one failure after a quiet minute reconnects at once.
    func testOldFailuresExpire() {
        let old = (0..<10).map { t0.addingTimeInterval(Double($0)) }
        let s = ReconnectPolicy.next(failures: old, now: t0.addingTimeInterval(70))
        XCTAssertEqual(s.action, .atOnce)
        XCTAssertEqual(s.failures.count, 1)
        let edge = ReconnectPolicy.next(failures: [t0, t0, t0], now: t0.addingTimeInterval(60))
        XCTAssertEqual(edge.action, .atOnce, "exactly 60 s old no longer counts")
    }

    /// Request ids are unique across threads (a reply is matched to its request by id) and start at 2.
    func testRequestIdsAreUniqueUnderConcurrency() {
        let ids = RequestIds(), lock = NSLock()
        var seen: [Int] = []
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in
            let i = ids.next(); lock.lock(); seen.append(i); lock.unlock()
        }
        XCTAssertEqual(Set(seen).count, 1000)
        XCTAssertEqual(seen.min(), 2)
        XCTAssertEqual(seen.max(), 1001)
    }

    #if canImport(CoreBluetooth)
    func testStateIsConnected() {
        XCTAssertTrue(TetherLink.State.connected(transport: "l2cap").isConnected)
        XCTAssertFalse(TetherLink.State.connecting.isConnected)
        XCTAssertFalse(TetherLink.State.handshaking.isConnected)
    }
    #endif
}

/// What the link does with the peripheral it holds when it (re)starts, and renewing a pending connect (#15).
final class LinkStartTests: XCTestCase {
    func testStepsPerPhase() {
        XCTAssertEqual(LinkStart.step(poweredOn: false, paired: true, held: .none, sessionOrSetup: false), .notReady)
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: false, held: .connecting, sessionOrSetup: false), .unpaired)
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: .connecting, sessionOrSetup: false), .waitForConnect)
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: .connected, sessionOrSetup: false), .resume)
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: .connected, sessionOrSetup: true), .keep)
        for p in [LinkStart.Phase.none, .disconnected, .disconnecting] {
            XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: p, sessionOrSetup: false), .connect, "\(p)")
        }
    }

    /// The bug: after cancelling a pending connect, CoreBluetooth still reports the peripheral as connecting for a
    /// while. Holding on to it, the start waited for a connect that never completes; forgetting it connects again.
    func testRenewingAPendingConnectConnectsAgain() {
        var held = LinkStart.Phase.connecting
        let r = LinkStart.renew(held)
        XCTAssertTrue(r.cancel)
        XCTAssertTrue(r.forget, "the cancelled peripheral is forgotten at once")
        // Kept (the old behaviour), it still reads as connecting right after the cancel: the start would wait.
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: held, sessionOrSetup: false), .waitForConnect)
        if r.forget { held = .none }
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: held, sessionOrSetup: false), .connect)
    }

    /// Renewing never cancels a connected peripheral (a restored connection is resumed, not dropped).
    func testRenewingKeepsAConnection() {
        let r = LinkStart.renew(.connected)
        XCTAssertFalse(r.cancel)
        XCTAssertFalse(r.forget)
        XCTAssertEqual(LinkStart.step(poweredOn: true, paired: true, held: .connected, sessionOrSetup: false), .resume)
        for p in [LinkStart.Phase.none, .disconnected, .disconnecting] { XCTAssertFalse(LinkStart.renew(p).cancel, "\(p)") }
    }

    func testAWakeIsAnsweredOrStartsASession() {
        // 2026-11-25: the Android phone closed a session that stayed silent after its wake, and the suspended app was
        // never told; it now answers every wake, and sets a session up when it has none.
        XCTAssertEqual(WakeCheck.onWake(hasSession: true, settingUp: false), .answer)
        XCTAssertEqual(WakeCheck.onWake(hasSession: false, settingUp: false), .newSession)
        XCTAssertEqual(WakeCheck.onWake(hasSession: false, settingUp: true), .ignore)
        let woken = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(WakeCheck.stale(lastReceived: woken.addingTimeInterval(-60), wokenAt: woken))
        XCTAssertFalse(WakeCheck.stale(lastReceived: woken.addingTimeInterval(0.2), wokenAt: woken))
    }

    /// A GATT fallback after a failed L2CAP open tries L2CAP again (1, 2, 5 min); one for a phone without L2CAP never.
    func testL2capUpgradeOnlyAfterAFailedOpenAndThreeTimesAtMost() {
        XCTAssertTrue(L2capUpgrade.worthRetrying("L2CAP open failed: No such L2CAP connection"))
        XCTAssertTrue(L2capUpgrade.worthRetrying("L2CAP timeout"))
        XCTAssertFalse(L2capUpgrade.worthRetrying("PSM read failed: empty"), "Android 8 / 9: no L2CAP at all")
        XCTAssertFalse(L2capUpgrade.worthRetrying("L2CAP without streams"))
        XCTAssertEqual((0..<4).map { L2capUpgrade.delay(afterTries: $0) }, [60, 120, 300, nil])
    }

    /// #88: another Tether phone nearby refused this iPhone; it is ignored for a while and the paired phone is reported.
    func testAnotherTetherPhoneThatRefusesIsIgnoredNotReported() {
        let ours = UUID(), stranger = UUID(), t0 = Date(timeIntervalSince1970: 1_000)
        // Reconnecting: a reject 2 from a phone other than the paired one is a stranger; from the paired one it is reported.
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 2, from: stranger, known: ours, pairing: false, earlierPairingRejects: 0), .stranger)
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 2, from: ours, known: ours, pairing: false, earlierPairingRejects: 0), .report)
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 2, from: stranger, known: nil, pairing: false, earlierPairingRejects: 0), .report,
                       "no session yet with any phone: nothing to compare with")
        // Pairing: the first refusal may be a stranger, a second one means the code was refused.
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 3, from: stranger, known: nil, pairing: true, earlierPairingRejects: 0), .stranger)
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 3, from: ours, known: nil, pairing: true, earlierPairingRejects: 1), .report)
        // Other reasons keep their own handling.
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 4, from: stranger, known: ours, pairing: false, earlierPairingRejects: 0), .report)
        XCTAssertEqual(ForeignPeripherals.verdict(reason: 1, from: stranger, known: ours, pairing: false, earlierPairingRejects: 0), .report)

        var f = ForeignPeripherals()
        f.add(stranger, now: t0)
        XCTAssertTrue(f.ignores(stranger, now: t0.addingTimeInterval(60)))
        XCTAssertFalse(f.ignores(ours, now: t0.addingTimeInterval(60)))
        XCTAssertFalse(f.ignores(stranger, now: t0.addingTimeInterval(ForeignPeripherals.ignoreFor + 1)), "tried again after 10 min")
        f.add(stranger, now: t0)
        f.clear()
        XCTAssertFalse(f.ignores(stranger, now: t0), "a new pairing starts with a clean slate")
    }

    /// Android says "services changed" for any app's GATT change: an L2CAP session is checked, not restarted.
    func testServicesChangedKeepsAnAnsweringL2capSession() {
        XCTAssertEqual(ServicesChanged.action(settingUp: false, hasSession: true, transport: "l2cap"), .checkSession)
        XCTAssertEqual(ServicesChanged.action(settingUp: false, hasSession: true, transport: "gatt"), .restart, "GATT uses the handles")
        XCTAssertEqual(ServicesChanged.action(settingUp: false, hasSession: false, transport: "l2cap"), .restart, "handshaking")
        XCTAssertEqual(ServicesChanged.action(settingUp: true, hasSession: false, transport: "none"), .rediscover)
        XCTAssertEqual(ServicesChanged.action(settingUp: false, hasSession: false, transport: "none"), .ignore)
    }
}

final class LinkQualityTests: XCTestCase {
    private func quality(
        transport: LinkQuality.Transport? = .relay,
        rtt: Double?,
        loss: Double,
        gap: Double? = nil
    ) -> LinkQuality {
        LinkQuality.evaluate(
            transport: transport,
            path: .webrtc,
            lastRoundTripMs: rtt,
            recentLossFraction: loss,
            recentWorstGapMs: gap
        )
    }

    func testDisconnectedHasNoBars() {
        let result = quality(transport: nil, rtt: 1, loss: 0)
        XCTAssertEqual(result.bars, 0)
        XCTAssertEqual(result.label, .noConnection)
    }

    func testBluetoothWithoutLossIsExcellentWithoutRoundTripSample() {
        let result = quality(transport: .bluetooth, rtt: nil, loss: 0)
        XCTAssertEqual(result.bars, 4)
        XCTAssertEqual(result.label, .excellent)
    }

    func testRoundTripAndLossThresholdsAreStrict() {
        let cases: [(rtt: Double, loss: Double, bars: Int, label: LinkQuality.Label)] = [
            (149.9, 0.019, 4, .excellent),
            (150, 0.019, 3, .good),
            (299.9, 0.049, 3, .good),
            (300, 0.049, 2, .fair),
            (599.9, 0.099, 2, .fair),
            (600, 0.099, 1, .poor),
            (100, 0.02, 3, .good),
            (100, 0.05, 2, .fair),
            (100, 0.10, 1, .poor)
        ]

        for sample in cases {
            let result = quality(rtt: sample.rtt, loss: sample.loss)
            XCTAssertEqual(result.bars, sample.bars, "RTT \(sample.rtt), loss \(sample.loss)")
            XCTAssertEqual(result.label, sample.label, "RTT \(sample.rtt), loss \(sample.loss)")
        }
    }

    /// A relay link whose first keep-alive has not come back yet is not "poor": loss alone decides.
    func testRelayWithoutRoundTripSampleIsNotPoor() {
        let q = LinkQuality.evaluate(transport: .relay, path: .relay, lastRoundTripMs: nil,
                                     recentLossFraction: 0, recentWorstGapMs: nil)
        XCTAssertEqual(q.label, .good)
        XCTAssertEqual(LinkQuality.evaluate(transport: .relay, path: .relay, lastRoundTripMs: nil,
                                            recentLossFraction: 0.2, recentWorstGapMs: nil).label, .poor)
    }

    func testRecentLongGapCapsQualityAtTwoBars() {
        XCTAssertEqual(quality(rtt: 100, loss: 0, gap: 1_500).bars, 4)
        let result = quality(rtt: 100, loss: 0, gap: 1_501)
        XCTAssertEqual(result.bars, 2)
        XCTAssertEqual(result.label, .fair)
    }
}
