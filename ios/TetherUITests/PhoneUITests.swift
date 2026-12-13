import XCTest

/// Recents and the Keypad. Demo calls: 0 Sara (incoming), 1 Daniel (outgoing), 2 Nima (missed), 3 Bank (incoming),
/// 10–12 unknown numbers (a test number, a short code, a USSD code).
final class PhoneUITests: TetherUITestCase {

    // MARK: Recents

    func testRecentsListAndMissedFilter() {
        launch()
        openTab("Recents")
        wait(element("recents.list"))
        for id in [0, 1, 2, 3, 10, 11, 12] { wait(element("recent.\(id)"), "call \(id) missing from Recents") }
        tap(element("recents.filter").buttons["Missed"])
        wait(element("recent.2"))
        waitGone(element("recent.0"), "Missed still shows an answered call")
        tap(element("recents.filter").buttons["All"])
        wait(element("recent.0"))
    }

    func testRecentsDetailsMenu() {
        launch()
        openTab("Recents")
        hold(element("recent.1"))
        for item in ["Call", "Message", "Copy", "Block this Caller", "Delete from Recents"] {
            wait(button(item), "the call's menu has no \(item)")
        }
        tap(button("Message"))
        wait(bubble(7), "Message on a call did not open its conversation")
    }

    func testRecentsSearch() {
        launch()
        openTab("Recents")
        wait(element("recents.list"))
        element("recents.list").swipeDown()
        let field = wait(app.searchFields.firstMatch)
        tap(field)
        field.typeText("Nima")
        wait(element("recent.2"))
        waitGone(element("recent.0"), "search kept a call that does not match")
    }

    func testRecentsClearAsksFirst() {
        launch()
        openTab("Recents")
        tap(element("recents.edit"))
        tap(element("recents.clear"))
        dismissDialog(button("Clear All Recents"))
        XCTAssertTrue(element("recent.0").exists, "cancelling the question cleared Recents")
    }

    func testTappingACallDialsIt() {
        launch()
        openTab("Recents")
        tap(element("recent.1"))
        wait(element("incall.end"), "tapping a call in Recents did not open the call screen")
        XCTAssertEqual(element("incall.status").label, "calling…")
        wait(text("Daniel Brooks"))
    }

    // MARK: Keypad

    func testKeypadTypingAndDelete() {
        launch()
        openTab("Keypad")
        for k in ["5", "5", "5", "0", "1", "0", "2"] { tap(element("key.\(k)")) }
        let number = element("keypad.number")
        XCTAssertEqual(number.label.filter(\.isNumber), "5550102", "typed digits are not shown")
        tap(element("keypad.delete"))
        XCTAssertEqual(number.label.filter(\.isNumber), "555010")
        for k in ["*", "#"] { tap(element("key.\(k)")) }
        XCTAssertTrue(number.label.hasSuffix("*#"), "* and # are not typed: \(number.label)")
    }

    func testKeypadShowsTheContactsName() {
        launch()
        openTab("Keypad")
        for k in ["1", "5", "5", "5", "0", "1", "0", "1"] { tap(element("key.\(k)")) }
        wait(text("Sara Ahmadi"), "a contact's number typed on the Keypad does not show the name")
        XCTAssertTrue(element("keypad.call").isEnabled, "the call button is off with a number")
    }

    func testKeypadCallButtonStartsTheCallScreenAndEndReturns() {
        launch()
        openTab("Keypad")
        XCTAssertFalse(element("keypad.call").isEnabled, "the call button is on without a number")
        for k in ["1", "2", "3"] { tap(element("key.\(k)")) }
        tap(element("keypad.call"))
        wait(element("incall.end"), "the call button did not open the call screen")
        XCTAssertEqual(element("incall.status").label, "calling…")
        tap(element("incall.end"))
        waitGone(element("incall.end"), "End did not close the call screen")
        wait(element("key.1"), "End did not return to the Keypad")
    }

    func testKeypadCallOffWhenNotLinked() {
        launch(linked: false)
        openTab("Keypad")
        tap(element("key.1"))
        XCTAssertFalse(element("keypad.call").isEnabled, "the call button is on without the Android phone")
    }

    /// A carrier code on the Keypad opens the USSD sheet, not a call: the carrier's menu, a reply, the answer (demo).
    func testKeypadCarrierCodeOpensTheMenuAndARepliesGoIn() {
        launch()
        openTab("Keypad")
        for k in ["*", "1", "0", "0", "#"] { tap(element("key.\(k)")) }
        tap(element("keypad.call"))
        wait(app.navigationBars["Carrier code"], "a carrier code did not open the USSD sheet")
        XCTAssertFalse(element("incall.end").exists, "a carrier code started a call")
        let menu = wait(element("ussd.answer"), "no answer from the carrier")
        XCTAssertTrue(menu.label.contains("Balance"), menu.label)
        let field = wait(element("ussd.reply"), "no reply field while the menu is open")
        tap(field)
        field.typeText("1")
        tap(element("ussd.send"))
        wait(text("Your balance is 12.40. Valid until 30 Dec."), "the reply's answer did not show")
        waitGone(element("ussd.reply"), "the reply field stayed after the menu ended")
        tap(element("ussd.done"))
        waitGone(app.navigationBars["Carrier code"])
    }
}
