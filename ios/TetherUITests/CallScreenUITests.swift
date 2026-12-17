import XCTest

/// The in-call screen with the demo calls (-TetherDemoCall: an active call with Sara Ahmadi; -TetherDemoDialing,
/// -TetherDemoBusy, -TetherDemoCallFailed, -TetherDemoNoWifi; -TetherDemoRoutes for a headset and a car).
final class CallScreenUITests: TetherUITestCase {

    func testActiveCallShowsItsButtons() {
        launch(["-TetherDemoCall"])
        wait(element("incall.end"), "the call screen did not open")
        wait(text("Sara Ahmadi"))
        for id in ["incall.speaker", "incall.hold", "incall.mute", "incall.keypad", "incall.contacts", "incall.add", "incall.hide"] {
            XCTAssertTrue(wait(element(id)).exists, "\(id) missing")
        }
        XCTAssertTrue(element("incall.hold").isEnabled, "Hold is off during an active call")
        XCTAssertFalse(element("incall.add").isEnabled, "Add is on (not supported)")
        XCTAssertTrue(element("incall.status").label.contains(":"), "an active call shows no duration: \(element("incall.status").label)")
        XCTAssertFalse(element("incall.noAudio").exists, "the no-audio notice shows with the helper running")
    }

    /// Call waiting (2026-12-17): Daniel rings during the call with Sara. As in the Phone app: Decline, End & Accept and
    /// Hold & Accept, with Sara's call shown above.
    func testCallWaitingOffersHoldAndEndAccept() {
        launch(["-TetherDemoCall", "-TetherDemoWaiting"])
        wait(element("incall.holdAccept"), "no Hold & Accept")
        wait(text("Daniel Brooks"))
        for id in ["incall.decline", "incall.endAccept", "incall.other"] {
            XCTAssertTrue(element(id).exists, "\(id) missing")
        }
        XCTAssertFalse(element("incall.accept").exists, "a plain Accept beside the call-waiting answers")
        XCTAssertTrue(element("incall.other").label.contains("Sara Ahmadi"), element("incall.other").label)
        captureScreenshot("call-waiting")
    }

    /// The call in progress cannot be held: End & Accept only, never a Hold & Accept that would fail.
    func testCallWaitingWithoutHoldOffersEndAcceptOnly() {
        launch(["-TetherDemoCall", "-TetherDemoWaiting", "-TetherDemoNoHold"])
        wait(element("incall.endAccept"), "no End & Accept")
        XCTAssertFalse(element("incall.holdAccept").exists)
    }

    /// Two calls: Hold becomes Swap, the held call above.
    func testTwoCallsShowSwapAndTheHeldCall() {
        launch(["-TetherDemoCall", "-TetherDemoTwoCalls"])
        wait(element("incall.swap"), "no Swap")
        XCTAssertFalse(element("incall.hold").exists, "Hold beside Swap")
        XCTAssertTrue(element("incall.other").label.contains("Sara Ahmadi"), element("incall.other").label)
        captureScreenshot("two-calls")
    }

    /// A call waiting in the bar above the tabs: Decline and Answer, the call in progress counted as "+1".
    func testCallWaitingInTheCallBar() {
        launch(["-TetherDemoCall", "-TetherDemoWaiting", "-TetherDemoBanner"])
        wait(element("call.accessory.answer"), "no Answer in the call bar")
        XCTAssertTrue(element("call.accessory.decline").exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "+1")).firstMatch.exists, "no +1")
        captureScreenshot("call-waiting-bar")
    }

    func testEndClosesTheCallScreen() {
        launch(["-TetherDemoCall"])
        tap(element("incall.end"))
        waitGone(element("incall.end"), "End did not close the call screen")
        wait(app.tabBars.firstMatch, "the app is not back after the call")
    }

    /// "Call ended" is a small capsule around its text, not a bar across the screen.
    func testCallEndedNoticeHugsItsText() {
        launch(["-TetherDemoCall"])
        tap(element("incall.end"))
        // Read the frame at once: the notice goes away after a few seconds, and a screenshot first could outlast it.
        let frame = wait(element("toast.notice"), "no Call ended notice").frame
        XCTAssertLessThan(frame.width, app.frame.width * 0.6, "the notice spans the screen: \(frame)")
        XCTAssertEqual(frame.midX, app.frame.midX, accuracy: 2, "the notice is not centred")
        captureScreenshot("call-ended-notice")
    }

    func testDialingCallHoldIsOff() {
        launch(["-TetherDemoCall", "-TetherDemoDialing"])
        wait(element("incall.end"))
        XCTAssertEqual(element("incall.status").label, "calling…")
        XCTAssertFalse(element("incall.hold").isEnabled, "Hold is on before the call is answered")
        XCTAssertTrue(element("incall.mute").isEnabled)
    }

    func testCallKeypadTypesDigitsAndHides() {
        launch(["-TetherDemoCall"])
        tap(element("incall.keypad"))
        for k in ["1", "2", "#"] { tap(element("dtmf.\(k)")) }
        wait(text("12#"), "the call keypad does not show what was typed")
        tap(element("incall.keypad.hide"))
        wait(element("incall.speaker"), "Hide did not bring the call buttons back")
    }

    func testHideCallScreenThenReturnToCall() {
        launch(["-TetherDemoCall"])
        tap(element("incall.hide"))
        waitGone(element("incall.end"))
        tap(element("call.return"))
        wait(element("incall.end"), "the green bar did not bring the call screen back")
    }

    func testContactsButtonOpensContacts() {
        launch(["-TetherDemoCall"])
        tap(element("incall.contacts"))
        wait(element("contacts.list"), "Contacts on the call screen did not open the Contacts tab")
        wait(element("call.return"))
    }

    func testSpeakerAndMuteCanBeTapped() {
        launch(["-TetherDemoCall"])
        tap(element("incall.speaker"))
        tap(element("incall.mute"))
        tap(element("incall.hold"))
        wait(element("incall.end"), "a call button closed the call screen")
    }

    func testAudioMenuWithHeadsets() {
        launch(["-TetherDemoCall", "-TetherDemoRoutes"])
        tap(button("Audio"))
        wait(button("Headset"), "the audio menu has no headset")
        XCTAssertTrue(button("Wired Headset").exists)
        XCTAssertTrue(button("Speaker").exists)
    }

    /// With CarPlay the Audio button is iOS's own route picker (so the Dynamic Island shows the same route), not our menu.
    func testCarPlayUsesSystemRoutePicker() {
        launch(["-TetherDemoCall", "-TetherDemoCarPlay"])
        wait(element("incall.audio.system"), "no system route picker with CarPlay connected")
        XCTAssertFalse(element("incall.speaker").exists, "the Speaker toggle should give way to the system picker")
        element("incall.audio.system").tap()
        sleep(1)
        captureScreenshot("carplay-route-picker")
        XCTAssertFalse(button("Car").exists, "our own audio menu opened (it lists the car)")
    }

    func testBusyCall() {
        launch(["-TetherDemoCall", "-TetherDemoBusy"])
        wait(element("incall.status"))
        XCTAssertEqual(element("incall.status").label, "Busy")
        wait(element("incall.end"), "End must remain visible to stop the busy tone")
        XCTAssertTrue(element("incall.end").isEnabled, "End must stop the busy tone")
        for id in ["incall.speaker", "incall.hold", "incall.mute"] {
            XCTAssertFalse(element(id).exists, "\(id) should be hidden after the call ended")
            XCTAssertFalse(element(id).isHittable, "\(id) should not be hittable after the call ended")
        }
        tap(element("incall.end"))
        waitGone(element("incall.end"))
    }

    func testCallFailed() {
        launch(["-TetherDemoCall", "-TetherDemoCallFailed"])
        wait(element("incall.status"))
        XCTAssertEqual(element("incall.status").label, "Call failed")
        wait(element("incall.end"), "End should remain visible while the failure tone plays")
        XCTAssertTrue(element("incall.end").isEnabled)
        for id in ["incall.speaker", "incall.hold", "incall.mute"] {
            XCTAssertFalse(element(id).exists, "\(id) should be hidden after the call ended")
            XCTAssertFalse(element(id).isHittable, "\(id) should not be hittable after the call ended")
        }
    }

    func testNoCallAudioNotice() {
        launch(["-TetherDemoCall", "-TetherDemoNoWifi"])
        wait(element("incall.noAudio"), "no notice when the Android phone's audio helper cannot start without Wi-Fi")
    }

    func testReconnectingStatusShowsOnCallScreenAndCallBar() {
        launch(["-TetherDemoCall", "-TetherDemoReconnecting"])
        let status = wait(element("incall.status"), "the call screen did not show its status")
        XCTAssertEqual(status.label, "Reconnecting…")
        XCTAssertFalse(element("incall.weak").exists, "a lost link says Reconnecting…, not Weak connection")
        captureScreenshot("call-screen-reconnecting")

        tap(element("incall.hide"))
        let callBar = wait(element("call.return"), "the call bar did not return")
        XCTAssertTrue(callBar.label.contains("Reconnecting…"), "the call bar did not replace its subtitle: \(callBar.label)")
        captureScreenshot("call-bar-reconnecting")
    }

    func testWeakConnectionNoteOnlyWhenWeak() {
        launch(["-TetherDemoCall", "-TetherDemoWeakLink"])
        wait(element("incall.weak"), "a weak link shows no Weak connection note")
        captureScreenshot("call-screen-weak")
        app.terminate()
        launch(["-TetherDemoCall"])
        wait(element("incall.status"), "the call screen did not show its status")
        XCTAssertFalse(element("incall.weak").exists, "a good link shows a Weak connection note")
    }
}
