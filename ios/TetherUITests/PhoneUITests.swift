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
        tap(element("recents.filter"))
        tap(button("Missed"))
        wait(element("recent.2"))
        waitGone(element("recent.0"), "Missed still shows an answered call")
        tap(element("recents.filter"))
        tap(button("All"))
        wait(element("recent.0"))
    }

    func testFavouritesStripAndContactMenu() {
        launch()
        openTab("Recents")
        wait(element("recents.favourites"))
        wait(element("recents.favourite.0"))
        XCTAssertTrue(element("recents.favourite.1").exists)
        XCTAssertFalse(element("recents.favourite.2").exists, "a non-favourite is in the Favourites strip")
        hold(element("recents.favourite.0"))
        for item in ["Call", "Message", "Open Contact"] {
            wait(button(item), "a favourite has no \(item) action")
        }
        tap(button("Open Contact"))
        wait(element("contact.detail"))
        wait(text("Sara Ahmadi"))
    }

    func testTappingAFavouriteCallsItsDefaultNumber() {
        launch()
        openTab("Recents")
        tap(element("recents.favourite.0"))
        wait(element("incall.end"), "tapping a favourite did not call its default number")
        wait(text("Sara Ahmadi"))
    }

    func testRecentsDetailsMenu() {
        launch()
        openTab("Recents")
        hold(scrollTo(element("recent.1")))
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

    /// Edit: rows can be picked and deleted (selection works only there); Done leaves nothing selected.
    func testRecentsEditSelectsAndDeletes() {
        launch()
        openTab("Recents")
        tap(element("recents.edit"))
        XCTAssertFalse(element("recents.delete").isEnabled, "Delete is on with nothing picked")
        tap(element("recent.0"))
        tap(element("recent.1"))
        wait(element("recents.delete"))
        XCTAssertTrue(element("recents.delete").isEnabled, "picking rows did not enable Delete")
        captureScreenshot("recents-edit")
        tap(element("recents.delete"))
        waitGone(element("recent.0"), "the picked call is still in Recents")
        waitGone(element("recent.1"), "the picked call is still in Recents")
        wait(element("recent.2"), "a call that was not picked was deleted")
        wait(element("recents.edit"), "Delete did not leave Edit")
    }

    func testTappingACallOpensTheContact() {
        launch()
        openTab("Recents")
        tap(scrollTo(element("recent.1")))
        wait(element("contact.detail"), "tapping a saved contact's call in Recents did not open the contact card")
        XCTAssertFalse(element("incall.end").exists, "tapping a call in Recents started a call")
    }

    func testCallingDuringACallAsksFirst() {
        launch()
        openTab("Recents")
        tap(scrollTo(element("recent.call.1")))
        wait(element("incall.end"))
        tap(element("incall.hide"))
        tap(scrollTo(element("recent.call.2")))
        wait(element("busyDial.endAndCall"), "a call tapped during a call started without asking")
        XCTAssertFalse(element("incall.end").exists, "a second call screen opened before the owner chose")
        // The question names the number tapped last, each time.
        for row in [2, 3] {
            if row != 2 { tap(scrollTo(element("recent.call.\(row)"))) }
            let name = element("recent.\(row)").staticTexts.firstMatch.label
            let alert = wait(app.alerts.firstMatch)
            XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).count > 0,
                          "the question does not name \(name), the call tapped")
            tap(alert.buttons["Cancel"])
            XCTAssertFalse(alert.waitForExistence(timeout: 1), "Cancel did not close the question")
        }
    }

    func testPhoneButtonDialsTheCall() {
        launch()
        openTab("Recents")
        tap(scrollTo(element("recent.call.1")))
        wait(element("incall.end"), "the phone button in Recents did not open the call screen")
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
        let contact = wait(element("keypad.contact"), "a contact's number typed on the Keypad does not show the name")
        XCTAssertEqual(contact.label, "Sara Ahmadi")
        XCTAssertTrue(element("keypad.call").isEnabled, "the call button is off with a number")
    }
    func testKeypadMatchedContactOpensContactCard() {
        launch()
        openTab("Keypad")
        for k in ["1", "5", "5", "5", "0", "1", "0", "1"] { tap(element("key.\(k)")) }
        tap(element("keypad.contact"))
        wait(element("contact.detail"), "a matched contact's name did not open its contact card")
        wait(text("Sara Ahmadi"))
    }

    func testKeypadUnknownNumberCanBeAdded() {
        launch()
        openTab("Keypad")
        for k in ["5", "5", "5", "0", "1", "0", "4"] { tap(element("key.\(k)")) }
        tap(element("keypad.addNumber"))
        wait(app.navigationBars["New contact"], "Add Number did not open the contact editor")
        XCTAssertEqual(app.textFields["Phone"].value as? String, "5550104", "the keypad number was not prefilled")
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
