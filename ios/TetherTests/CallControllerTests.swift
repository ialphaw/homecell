import AVFoundation
import CallKit
import XCTest
@_spi(TetherApp) import TetherCore
@testable import Tether

/// CallKit's provider callbacks (#15): they arrive on the main queue in CallKit's order and must take effect right
/// there. Wrapped in a Task each, a didDeactivate could run before the didActivate that came first.
@MainActor
final class CallControllerTests: XCTestCase {
    var m: AppModel { AppModel.shared }
    private var session: AVAudioSession { AVAudioSession.sharedInstance() }

    override func setUp() async throws {
        await MainActor.run {
            AppModel.shared.resetForTests()
            let c = AppModel.shared.calls
            c.providerDidReset(c.provider)
        }
    }

    func testSessionCallbacksTakeEffectAtOnceAndInOrder() {
        let c = m.calls
        let p = c.provider
        XCTAssertFalse(c.audioSessionActive)
        c.provider(p, didActivate: session)
        XCTAssertTrue(c.audioSessionActive, "applied before the callback returns, not in a later Task")
        c.provider(p, didDeactivate: session)
        XCTAssertFalse(c.audioSessionActive)
        // A quick deactivate / activate pair (a second call taking over the session) ends active.
        c.provider(p, didDeactivate: session)
        c.provider(p, didActivate: session)
        XCTAssertTrue(c.audioSessionActive)
        c.providerDidReset(p)
        XCTAssertFalse(c.audioSessionActive, "a reset forgets the session")
        XCTAssertNil(m.callScreen)
    }

    func testLostProviderMatchesUnknownCallProviderOnly() {
        let unknown = NSError(domain: CXErrorDomainRequestTransaction,
                              code: CXErrorCodeRequestTransactionError.Code.unknownCallProvider.rawValue)
        let empty = NSError(domain: CXErrorDomainRequestTransaction,
                            code: CXErrorCodeRequestTransactionError.Code.emptyTransaction.rawValue)
        let other = NSError(domain: NSCocoaErrorDomain,
                            code: CXErrorCodeRequestTransactionError.Code.unknownCallProvider.rawValue)
        XCTAssertTrue(CallController.lostProvider(unknown))
        XCTAssertFalse(CallController.lostProvider(empty))
        XCTAssertFalse(CallController.lostProvider(other))
    }

    func testRebuildCallKitReplacesProviderAndIgnoresStaleCallbacks() {
        let c = m.calls
        let old = c.provider
        c.rebuildCallKit("test")
        XCTAssertTrue(c.provider !== old, "idle rebuild replaces the provider")

        // A retried outgoing call already has its call screen and active session on the new provider:
        // a late providerDidReset or didDeactivate from the invalidated old provider must not wipe it out.
        let newProvider = c.provider
        m.callScreen = CallScreen(uuid: UUID(), number: "+10000000001", name: nil, state: "dialing", incoming: false, sub: nil)
        c.provider(newProvider, didActivate: session)
        XCTAssertTrue(c.audioSessionActive)

        c.provider(old, didDeactivate: session)
        c.providerDidReset(old)
        XCTAssertTrue(c.audioSessionActive, "stale provider callbacks are ignored")
        XCTAssertNotNil(m.callScreen, "stale providerDidReset does not clear the new call screen")
    }

    func testRebuildCallKitDefersWhileCallIsActiveAndRunsAfterLinkLost() {
        let c = m.calls
        let before = c.provider
        c.handle(CallInfo(cid: "c1", num: "+10000000001", name: nil, state: "active", dir: "out", sub: nil, since: nil, cause: nil, hold: true, elsewhere: nil, at: nil))
        c.rebuildCallKit("during call")
        XCTAssertTrue(c.provider === before, "rebuild waits while a call is up")

        c.linkLost()
        XCTAssertTrue(c.provider !== before, "pending rebuild runs once linkLost clears all calls")
    }

    private func call(_ state: String, tone: String? = nil, dir: String = "out", cid: String = "c1") -> CallInfo {
        CallInfo(cid: cid, num: cid == "c1" ? "+10000000001" : "+10000000002", state: state, dir: dir,
                 cause: tone == "busy" ? "BUSY" : nil, hold: true, tone: tone)
    }

    /// A dialed call that ends busy: the call screen says "Busy" and the tone plays for CallEndTone.seconds, then the
    /// call ends (CallKit is told after the tone).
    func testBusyToneKeepsTheCallForThreeSecondsThenEnds() async throws {
        let c = m.calls
        c.handle(call("dialing"))
        c.handle(call("ended", tone: "busy"))
        XCTAssertEqual(m.callScreen?.state, "ended")
        XCTAssertEqual(m.callScreen?.endTone, .busy)
        XCTAssertEqual(m.audio.endTone, .busy)
        XCTAssertFalse(m.audio.ringback, "the ringback gives way to the tone")
        try await Task.sleep(nanoseconds: UInt64((CallEndTone.seconds + 0.5) * 1e9))
        XCTAssertNil(m.callScreen, "the call ended after the tone")
        XCTAssertNil(m.audio.endTone)
    }

    func testEndingDuringTheToneStopsItAtOnce() {
        let c = m.calls
        c.handle(call("active"))
        c.handle(call("ended", tone: "congestion"))
        guard let uuid = m.callScreen?.uuid else { return XCTFail("no call screen") }
        XCTAssertEqual(m.callScreen?.endTone, .congestion)
        c.end(uuid)
        XCTAssertNil(m.callScreen)
        XCTAssertNil(m.audio.endTone)
    }

    /// Calls are in the Phone app's Recents unless the owner switched that off (as a SIM's calls are; 2026-12-01).
    func testCallsInPhoneRecentsByDefault() {
        let d = UserDefaults.standard, key = CallController.phoneRecentsKey
        let saved = d.object(forKey: key)
        defer { if let saved { d.set(saved, forKey: key) } else { d.removeObject(forKey: key) } }
        d.removeObject(forKey: key)
        XCTAssertTrue(CallController.callsInPhoneRecents, "on when never set")
        d.set(false, forKey: key)
        XCTAssertFalse(CallController.callsInPhoneRecents, "an owner's off is kept")
        m.calls.applyRecentsSetting()
        XCTAssertFalse(m.calls.provider.configuration.includesCallsInRecents)
        d.set(true, forKey: key)
        m.calls.applyRecentsSetting()
        XCTAssertTrue(m.calls.provider.configuration.includesCallsInRecents)
    }

    func testANewCallStopsTheTone() {
        let c = m.calls
        c.handle(call("active"))
        c.handle(call("ended", tone: "busy"))
        c.handle(call("ringing", dir: "in", cid: "c2"))
        XCTAssertNil(m.audio.endTone)
        XCTAssertNotEqual(m.callScreen?.state, "ended")
    }

    func testLinkDropDuringCallReconnectedWithinGraceKeepsCall() async throws {
        m.callLinkGraceDurationForTests = .milliseconds(60)
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("active")))
        m.linkChanged(.searching)

        XCTAssertNotNil(m.callScreen)
        m.linkChanged(.connected(transport: "relay"))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(m.activeCalls["c1"]?.cid, "c1")
        XCTAssertTrue(m.calls.hasCalls)
    }

    func testLinkDropDuringCallEndsItAfterGrace() async throws {
        m.callLinkGraceDurationForTests = .milliseconds(20)
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("active")))
        m.linkChanged(.searching)

        XCTAssertNotNil(m.callScreen)
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertTrue(m.activeCalls.isEmpty)
        XCTAssertFalse(m.calls.hasCalls)
        XCTAssertNil(m.callScreen)
    }

    func testLinkDropWithRemoteCallEndsItImmediately() {
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wireJSON(MsgType.callState,
                         #"{"cid":"c1","num":"+10000000001","state":"active","dir":"in","hold":true,"elsewhere":true,"where":"Another client"}"#))
        XCTAssertFalse(m.calls.hasCalls)
        XCTAssertEqual(m.remoteCalls.map(\.cid), ["c1"])

        m.linkChanged(.searching)

        XCTAssertFalse(m.calls.hasCalls)
        XCTAssertTrue(m.remoteCalls.isEmpty)
        XCTAssertNil(m.callScreen)
    }

    func testEndingCallDuringLinkGraceCleansItLocally() async throws {
        m.callLinkGraceDurationForTests = .milliseconds(200)
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("active")))
        m.linkChanged(.searching)
        let uuid = try XCTUnwrap(m.callScreen?.uuid)

        m.calls.end(uuid)

        XCTAssertTrue(m.activeCalls.isEmpty)
        XCTAssertFalse(m.calls.hasCalls)
        XCTAssertNil(m.callScreen)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(m.calls.hasCalls)
    }

    /// 2026-12-15: hung up during a weak-signal drop that outlasted the grace; on reconnect the Android phone still had
    /// the call, and it reopened on the iPhone. It must be ended there instead, with nothing shown here.
    func testCallHungUpDuringALongDropIsEndedOnReconnectNotShownAgain() async throws {
        m.callLinkGraceDurationForTests = .milliseconds(20)
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("active")))
        m.linkChanged(.searching)
        m.calls.end(try XCTUnwrap(m.callScreen?.uuid))
        try await Task.sleep(for: .milliseconds(80))   // past the grace: the link counts as lost

        var sent: [(String, String?)] = []
        m.sentForTests = { type, body, _, _ in sent.append((type, (body as? CallRef)?.cid)) }
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callList, CallList(calls: [call("active")])))

        XCTAssertTrue(sent.contains { $0.0 == MsgType.callEnd && $0.1 == "c1" }, "ended on the Android phone")
        XCTAssertTrue(m.activeCalls.isEmpty, "no call bar")
        XCTAssertFalse(m.calls.hasCalls)
        XCTAssertNil(m.callScreen, "no call screen")
        XCTAssertFalse(m.showCallScreen)

        feed(m, wire(MsgType.callState, call("active")))   // a late state on its way before the end landed
        XCTAssertTrue(m.activeCalls.isEmpty)
        XCTAssertNil(m.callScreen)

        feed(m, wire(MsgType.callList, CallList(calls: [])))   // ended there: the next call with any id rings normally
        XCTAssertFalse(m.calls.wasHungUpHere("c1"))
    }

    func testRingingOnlyCallDoesNotReconnectOnLongRelaySilence() async {
        let reconnectAttempt = expectation(description: "ringing call must not reconnect the relay")
        reconnectAttempt.isInverted = true
        m.relayCallWatchdogProbeForTests = { 10 }
        m.relayCallWatchdogReconnectForTests = { _ in reconnectAttempt.fulfill() }
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("ringing", dir: "in")))

        await fulfillment(of: [reconnectAttempt], timeout: 0.4)
    }

    /// 2026-12-17: the link came back 1.1 s after the grace ended the call here, the Android phone still had it, and its
    /// screen opened again. A call given up here is ended there on reconnect instead, never shown again.
    func testCallGivenUpAfterTheGraceIsEndedOnReconnectNotReopened() async throws {
        m.callLinkGraceDurationForTests = .milliseconds(20)
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callState, call("active")))
        m.linkChanged(.searching)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(m.callScreen, "given up after the grace")

        var sent: [(String, String?)] = []
        m.sentForTests = { type, body, _, _ in sent.append((type, (body as? CallRef)?.cid)) }
        m.linkChanged(.connected(transport: "relay"))
        feed(m, wire(MsgType.callList, CallList(calls: [call("active")])))

        XCTAssertTrue(sent.contains { $0.0 == MsgType.callEnd && $0.1 == "c1" }, "ended on the Android phone")
        XCTAssertNil(m.callScreen, "not shown again")
        XCTAssertFalse(m.calls.hasCalls)
    }

    /// A second call ringing during a call takes the screen with the call in progress beside it (Decline, End & Accept,
    /// Hold & Accept); declined, the screen goes back to the call in progress.
    func testCallWaitingTakesTheScreenAndGivesItBack() throws {
        let c = m.calls
        c.handle(call("active", dir: "in"))
        let first = try XCTUnwrap(m.callScreen?.uuid)
        c.handle(call("ringing", dir: "in", cid: "c2"))
        XCTAssertNotEqual(m.callScreen?.uuid, first)
        XCTAssertEqual(m.callScreen?.state, "ringing")
        XCTAssertEqual(m.callScreen?.other?.uuid, first)
        XCTAssertEqual(m.callScreen?.other?.state, "active")
        XCTAssertEqual(m.callScreen?.answers, [.holdAndAnswer, .endAndAnswer])

        c.handle(call("ended", dir: "in", cid: "c2"))
        XCTAssertEqual(m.callScreen?.uuid, first)
        XCTAssertEqual(m.callScreen?.state, "active")
        XCTAssertNil(m.callScreen?.other)
    }

    /// Two calls: the active one on screen with Swap, the held one beside it; after a swap the screen follows.
    func testTwoCallsShowTheActiveOneAndFollowASwap() throws {
        let c = m.calls
        c.handle(call("active", dir: "in"))
        c.handle(call("ringing", dir: "in", cid: "c2"))
        c.handle(call("holding", dir: "in"))
        c.handle(call("active", dir: "in", cid: "c2"))
        let second = try XCTUnwrap(m.callScreen?.uuid)
        XCTAssertEqual(m.callScreen?.state, "active")
        XCTAssertEqual(m.callScreen?.other?.state, "holding")
        XCTAssertTrue(m.callScreen?.canSwap == true)

        c.handle(call("holding", dir: "in", cid: "c2"))
        c.handle(call("active", dir: "in"))
        XCTAssertNotEqual(m.callScreen?.uuid, second, "the resumed call takes the screen")
        XCTAssertEqual(m.callScreen?.other?.uuid, second)
        XCTAssertEqual(m.callScreen?.other?.state, "holding")
    }

    /// CallKit performs the start action of a call shown here (live on the Android phone when it came): until it has,
    /// actions on the call count as mirrored. In tests CallKit never performs it, so do it as CallKit would.
    private func started(_ uuids: UUID?...) {
        for case let u? in uuids { m.calls.performStart(u, number: "") }
    }

    private func holds() -> (sent: () -> [CallHold], answers: () -> [String]) {
        var holds: [CallHold] = [], answers: [String] = []
        m.sentForTests = { type, body, _, _ in
            if let h = body as? CallHold { holds.append(h) }
            if type == MsgType.callAnswer, let r = body as? CallRef { answers.append(r.cid) }
        }
        return ({ holds }, { answers })
    }

    /// CallKit's Hold & Accept is a hold of the call in progress, then the answer: only the answer goes to the Android
    /// phone, which holds the call itself as it answers (a hold sent first raced it on the network).
    func testHoldAndAcceptSendsOnlyTheAnswer() async throws {
        let c = m.calls
        c.handle(call("active", dir: "in"))
        c.handle(call("ringing", dir: "in", cid: "c2"))
        let waiting = try XCTUnwrap(m.callScreen?.uuid), first = try XCTUnwrap(m.callScreen?.other?.uuid)
        started(first)
        let log = holds()
        XCTAssertTrue(c.performHold(first, true))
        c.performAnswer(waiting)
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(log.sent(), [], "no hold sent")
        XCTAssertEqual(log.answers(), ["c2"])
    }

    /// A hold with a call waiting that no answer follows is still sent, a moment later.
    func testAHoldWithACallWaitingIsSentWhenNoAnswerFollows() async throws {
        let c = m.calls
        c.handle(call("active", dir: "in"))
        c.handle(call("ringing", dir: "in", cid: "c2"))
        let first = try XCTUnwrap(m.callScreen?.other?.uuid)
        started(first)
        let log = holds()
        XCTAssertTrue(c.performHold(first, true))
        XCTAssertEqual(log.sent(), [])
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(log.sent(), [CallHold(cid: "c1", on: true)])
    }

    /// A swap (hold of the active call and resume of the held one, in either order) sends only the resume: the Android
    /// phone holds the active call as it resumes the other.
    func testSwapSendsOnlyTheResumeInEitherOrder() async throws {
        let c = m.calls
        c.handle(call("holding", dir: "in"))
        c.handle(call("active", dir: "in", cid: "c2"))
        let active = try XCTUnwrap(m.callScreen?.uuid), held = try XCTUnwrap(m.callScreen?.other?.uuid)
        started(active, held)
        var log = holds()
        XCTAssertTrue(c.performHold(active, true))
        XCTAssertTrue(c.performHold(held, false))
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(log.sent(), [CallHold(cid: "c1", on: false)], "hold first, then resume")

        log = holds()
        XCTAssertTrue(c.performHold(held, false))
        XCTAssertTrue(c.performHold(active, true))
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(log.sent(), [CallHold(cid: "c1", on: false)], "resume first, then hold")
    }

    func testNoToneEndsAtOnce() {
        let c = m.calls
        c.handle(call("active"))
        c.handle(call("ended", tone: "ended"))
        XCTAssertNil(m.callScreen)
        XCTAssertNil(m.audio.endTone)
    }
}
