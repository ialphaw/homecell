import XCTest
@testable import TetherCore

final class CallGuardTests: XCTestCase {
    func testNewCallAfterAnEndedOneIsNeverBlocked() {
        var g = HangUpGuard()
        g.hungUp("aaaa1111", at: Date())
        XCTAssertEqual(g.check(cid: "bbbb2222", ended: false), .pass)     // the next call rings / dials normally
        XCTAssertEqual(g.check(cid: "bbbb2222", ended: true), .pass)
    }

    func testLateStatesForAHungUpCallAreDropped() {
        var g = HangUpGuard()
        let t = Date()
        g.hungUp("c1", at: t)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(0.5)), .drop)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(2.5)), .dropAndResend)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(3)), .drop)   // re-armed
        XCTAssertEqual(g.check(cid: "c1", ended: true, now: t.addingTimeInterval(4)), .pass)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(4.5)), .drop, "a late state after the end")
    }

    /// 2026-12-15: a call hung up during a long link drop came back on reconnect, because the guard forgot it after 30 s.
    func testAHangUpIsNeverForgottenWhileTheAndroidPhoneStillHasTheCall() {
        var g = HangUpGuard()
        let t = Date()
        g.hungUp("c1", at: t)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(95)), .dropAndResend,
                       "reported again 95 s later: ended there, not shown here")
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(95.5)), .drop)
        XCTAssertTrue(g.contains("c1"))
    }

    func testAHangUpIsForgottenOnceTheAndroidPhoneNoLongerHasTheCall() {
        var g = HangUpGuard()
        g.hungUp("c1"); g.hungUp("c2")
        g.retain(live: ["c2"])
        XCTAssertFalse(g.contains("c1"), "ended there")
        XCTAssertTrue(g.contains("c2"), "still there: still to end")
    }

    /// 2026-12-06: the network took 5.2 s to confirm a hang-up; Android reverted the call to active after its 5 s wait,
    /// after the iPhone had already shown it ended, and the revert showed the call again as "active elsewhere".
    func testARevertedHangUpAfterTheEndIsNotShownAgain() {
        var g = HangUpGuard()
        let t = Date()
        g.hungUp("c1", at: t)
        XCTAssertEqual(g.check(cid: "c1", ended: true, now: t.addingTimeInterval(0.1)), .pass)
        XCTAssertEqual(g.check(cid: "c1", ended: false, now: t.addingTimeInterval(5.2)), .dropAndResend, "hang up again")
        XCTAssertEqual(g.check(cid: "c1", ended: true, now: t.addingTimeInterval(5.4)), .pass)
    }

    func testResetForgetsEverything() {
        var g = HangUpGuard()
        g.hungUp("c1"); g.reset()
        XCTAssertEqual(g.check(cid: "c1", ended: false), .pass)
    }

    /// A call.answer lost on the link (protocol §4): the Android phone re-sends "ringing", and the answer goes again.
    func testAnAnswerIsSentAgainWhileTheCallStillRings() {
        var g = AnswerGuard()
        let t = Date()
        g.answered("c1", at: t)
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(0.5)), "the answer is on its way")
        XCTAssertTrue(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(2.5)))
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(3)), "re-armed")
        XCTAssertTrue(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(4.6)))
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: false, now: t.addingTimeInterval(5)), "connected")
        XCTAssertFalse(g.contains("c1"))
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(9)), "never after that")
    }

    func testAnAnswerIsNeverSentForOtherCallsOrAfterAHangUpOrAReset() {
        var g = AnswerGuard()
        let t = Date()
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: true, now: t), "not answered here")
        g.answered("c1", at: t)
        XCTAssertFalse(g.shouldResend(cid: "c2", stillRinging: true, now: t.addingTimeInterval(5)))
        g.forget("c1")   // hung up here
        XCTAssertFalse(g.shouldResend(cid: "c1", stillRinging: true, now: t.addingTimeInterval(5)))
        g.answered("c3", at: t); g.reset()
        XCTAssertFalse(g.shouldResend(cid: "c3", stillRinging: true, now: t.addingTimeInterval(5)))
        g.answered("c4", at: t)
        XCTAssertFalse(g.shouldResend(cid: "c4", stillRinging: true, now: t.addingTimeInterval(31)), "gave up")
        XCTAssertFalse(g.contains("c4"))
    }

    private func call(_ cid: String, _ state: String, hold: Bool = true) -> CallInfo {
        CallInfo(cid: cid, num: "+1000000000\(cid.suffix(1))", state: state, dir: "in", hold: hold)
    }

    /// A call waiting takes the screen with the call in progress beside it; with two calls the active one is shown and
    /// the held one beside it; an ended call is never either.
    func testCallStackShowsTheWaitingCallThenTheActiveOne() {
        let waiting = [call("c1", "active"), call("c2", "ringing")]
        XCTAssertEqual(CallStack.main(waiting)?.cid, "c2")
        XCTAssertEqual(CallStack.other(waiting, main: CallStack.main(waiting))?.cid, "c1")
        let two = [call("c2", "holding"), call("c1", "active"), call("c3", "ended")]
        XCTAssertEqual(CallStack.main(two)?.cid, "c1")
        XCTAssertEqual(CallStack.other(two, main: CallStack.main(two))?.cid, "c2")
        XCTAssertNil(CallStack.other([call("c1", "active"), call("c2", "ended")], main: call("c1", "active")))
    }

    /// Hold & Accept only when the call in progress can be held; a call that is not active (on hold, still dialing)
    /// leaves a plain Accept, as on the Android phone's own screen.
    func testCallWaitingAnswers() {
        XCTAssertEqual(CallStack.answers(mainState: "ringing", otherState: nil, otherHolds: true), [.answer])
        XCTAssertEqual(CallStack.answers(mainState: "ringing", otherState: "active", otherHolds: true), [.holdAndAnswer, .endAndAnswer])
        XCTAssertEqual(CallStack.answers(mainState: "ringing", otherState: "active", otherHolds: false), [.endAndAnswer])
        XCTAssertEqual(CallStack.answers(mainState: "ringing", otherState: "holding", otherHolds: true), [.answer])
        XCTAssertEqual(CallStack.answers(mainState: "active", otherState: "active", otherHolds: true), [])
        XCTAssertTrue(CallStack.canSwap(mainState: "active", otherState: "holding"))
        XCTAssertFalse(CallStack.canSwap(mainState: "holding", otherState: "active"))
        XCTAssertFalse(CallStack.canSwap(mainState: "active", otherState: nil))
    }
}
