import XCTest

/// Messages: the list, opening a conversation, search, selection, the Unread filter, a bubble's menu, compose, send.
/// Demo data: thread 1 Sara Ahmadi (messages 1–6), 2 Daniel Brooks, 3 Nima (alerts hidden), 4 Bank (blocked, a
/// one-time code in message 15), 5 rich text, 6 an unknown number; 2, 3 and 4 have an unread message.
final class MessagesUITests: TetherUITestCase {

    func testListShowsConversations() {
        launch()
        openMessages()
        for t in [1, 2, 3, 4, 5, 6] { wait(conversation(t), "conversation \(t) missing from the list") }
        XCTAssertTrue(text("Sara Ahmadi").exists)
        XCTAssertTrue(text("Perfect, see you there").exists, "the last message is the row's preview")
    }

    /// 1.3.1 broke this: the list's selection binding was on outside Edit, so a tap selected the row instead of
    /// opening it (fixed in 7db73e9).
    func testTappingAConversationOpensItAndBackReturns() {
        launch()
        openMessages()
        tap(conversation(1))
        wait(bubble(1), "tapping a conversation did not open it")
        wait(element("thread.composer"))
        XCTAssertTrue(bubble(6).exists)
        goBack()
        wait(conversation(2), "Back did not return to the list")
        // And a second conversation opens too (not only the first tap after launch).
        tap(conversation(2))
        wait(bubble(7), "the second conversation did not open")
    }

    func testThreadHeaderIsCenteredAndStacked() {
        launch()
        openMessages()
        tap(conversation(1))

        let header = wait(element("thread.title"))
        XCTAssertLessThanOrEqual(abs(header.frame.midX - app.frame.midX), 2, "the thread title should be centered in the navigation bar")
        XCTAssertGreaterThan(header.frame.height, 45, "the avatar should be stacked above the name")
    }

    /// The SIM button starts on the SIM the other side last wrote to: thread 5's texts came in on SIM 2 ("Work"),
    /// thread 1's on SIM 1 ("Personal").
    func testAConversationStartsOnTheSimTheLastTextCameIn() {
        launch()
        openMessages()
        tap(conversation(5))
        wait(element("thread.composer"))
        let work = element("sim.picker")
        wait(work, "the SIM button is missing with two SIMs")
        XCTAssertTrue(work.label.contains("Work"), "thread 5 did not start on the SIM its texts came in on: \(work.label)")
        goBack()
        tap(conversation(1))
        wait(element("thread.composer"))
        XCTAssertTrue(element("sim.picker").label.contains("Personal"), "thread 1: \(element("sim.picker").label)")
    }

    func testSearchShowsHitsAndOpeningOneWorks() {
        launch()
        openMessages()
        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }   // the search field sits under the large title until pulled down
        tap(field)
        field.typeText("booked")
        wait(element("searchHit.5"), "no hit for a word in a message")
        XCTAssertFalse(element("searchHit.1").exists, "a message without the word is a hit")
        tap(element("searchHit.5"))
        wait(bubble(5), "a search hit did not open its conversation")
    }

    /// As Messages searches: a contact's name finds their conversation once, not every message they sent; a word
    /// in a text finds that message.
    func testSearchingANameListsTheConversationOnceAndNotItsMessages() {
        launch()
        openMessages()
        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }
        tap(field)
        field.typeText("Sara")
        wait(element("searchConversation.1"), "a name did not find its conversation")
        for id in 1...6 { XCTAssertFalse(element("searchHit.\(id)").exists, "message \(id) is listed for a name search") }
        tap(element("searchConversation.1"))
        wait(bubble(6), "a conversation hit did not open it")
    }

    /// A phrase found in many texts, the results scrolled, then the search cancelled: the conversation list must come
    /// back whole, with its title, its first row and the tab bar, not under a blurred band (2.0.1 on a real phone).
    func testCancellingAScrolledSearchBringsTheListBack() {
        launch(["-TetherDemoManyThreads"], animated: true)
        openMessages()
        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }
        tap(field)
        field.typeText("login code")
        wait(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'searchHit.'")).firstMatch,
             "no hit for the phrase")
        app.swipeUp(); app.swipeUp()
        snap("search-scrolled")
        let cancel = app.buttons["Close"].exists ? app.buttons["Close"] : app.buttons["Cancel"]
        tap(cancel)
        sleep(2)
        snap("after-cancel")
        let first = wait(conversation(1), "the newest conversation is missing after cancelling the search")
        XCTAssertTrue(first.isHittable, "the first conversation is covered after cancelling the search")
        XCTAssertTrue(app.searchFields.firstMatch.isHittable, "the list did not come back at the top (search field hidden)")
        XCTAssertTrue(app.tabBars.buttons["Recents"].isHittable, "the tab bar stayed shrunk after cancelling the search")
    }

    private func snap(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    func testSearchWithoutHitsSaysNoResults() {
        launch()
        openMessages()
        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }
        tap(field)
        field.typeText("zzqqxx")
        wait(text("No results"))
    }

    func testSelectTwoShowsBulkActionsAndDoneLeavesSelection() {
        launch()
        openMessages()
        tap(element("messages.edit"))
        tap(button("Select Messages"))
        wait(element("messages.done"))
        tap(conversation(2))
        tap(conversation(3))
        let count = wait(element("messages.selectedCount"))
        XCTAssertEqual(count.label, "2 Selected")
        XCTAssertTrue(waitHittable(element("messages.read")).isEnabled, "Read is off for two unread conversations")
        XCTAssertTrue(element("messages.delete").isEnabled, "Delete is off with two selected")
        XCTAssertTrue(element("messages.selectAll").exists)
        // Delete asks first (and the question can be cancelled without deleting).
        tap(element("messages.delete"))
        dismissDialog(button("Delete 2 Conversations"))
        tap(element("messages.done"))
        waitGone(element("messages.selectedCount"), "Done did not leave selection mode")
        wait(element("messages.edit"))
        // After selecting, a tap opens a conversation again.
        tap(conversation(1))
        wait(bubble(1), "after selection mode a tap no longer opens a conversation")
    }

    func testSelectAllSelectsEveryConversation() {
        launch()
        openMessages()
        tap(element("messages.edit"))
        tap(button("Select Messages"))
        tap(element("messages.selectAll"))
        XCTAssertEqual(wait(element("messages.selectedCount")).label, "6 Selected")
        XCTAssertTrue(button("Deselect All").exists)
        tap(button("Deselect All"))
        XCTAssertEqual(element("messages.selectedCount").label, "0 Selected")
        assertOff("messages.delete", "Delete is on with nothing selected",
                  opens: app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete ' AND label CONTAINS 'Conversation'")).firstMatch)
    }

    func testUnreadFilterShowsOnlyUnreadConversations() {
        launch()
        openMessages()
        tap(element("messages.edit"))
        tap(button("Unread"))
        wait(app.navigationBars["Unread"], "the title does not say Unread")
        wait(conversation(2))
        XCTAssertTrue(conversation(3).exists)
        XCTAssertTrue(conversation(4).exists)
        XCTAssertFalse(conversation(1).exists, "a read conversation is shown under Unread")
        tap(element("messages.edit"))
        tap(button("All Messages"))
        wait(conversation(1), "All Messages did not bring the read conversations back")
    }
    func testKnownAndUnknownSenderFilters() {
        launch()
        openMessages()
        tap(element("messages.edit"))
        tap(button("Known Senders"))
        wait(conversation(1), "a known sender was hidden")
        XCTAssertFalse(conversation(6).exists, "an unknown sender appeared in Known Senders")
        tap(element("messages.edit"))
        tap(button("Unknown Senders"))
        wait(conversation(6), "the unknown sender was hidden")
        XCTAssertFalse(conversation(1).exists, "a known sender appeared in Unknown Senders")
    }


    func testReadAllMarksEverythingRead() {
        launch()
        openMessages()
        tap(element("messages.edit"))
        tap(button("Read All"))
        wait(text("3 unread messages will be marked as read here, on your Android phone and on your other devices."))
        tap(element("messages.readAllConfirm"))
        tap(element("messages.edit"))
        tap(button("Unread"))
        wait(text("No Unread Messages"), "Read All left unread conversations")
    }

    /// Read All is in the filter menu, not a row above the conversation list.
    func testReadAllLivesInFilterMenuWithoutUnreadHeader() {
        launch()
        openMessages()
        let unreadHeader = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "^[0-9]+ unread$")).firstMatch
        XCTAssertFalse(unreadHeader.exists, "the list should not have a separate unread header")

        tap(element("messages.edit"))
        tap(button("Read All"))
        wait(text("3 unread messages will be marked as read here, on your Android phone and on your other devices."))
        dismissDialog(button("Read All"))

        tap(element("messages.edit"))
        tap(button("Unread"))
        wait(conversation(2), "dismissing the confirmation marked conversations read")
        XCTAssertTrue(conversation(3).exists)
        XCTAssertTrue(conversation(4).exists)

        tap(element("messages.edit"))
        tap(button("Read All"))
        wait(text("3 unread messages will be marked as read here, on your Android phone and on your other devices."))
        tap(element("messages.readAllConfirm"))
        wait(text("No Unread Messages"), "confirming Read All left unread conversations")
    }

    func testRichTextConversationOpensAtItsNewestMessage() {
        launch(["-TetherDemoRich"])
        let newest = wait(bubble(22), "the latest rich-text message did not show")
        let transcript = element("thread.transcript")
        let sentStatus = wait(text("Sent as Text Message"))

        XCTAssertTrue(newest.isHittable, "the latest rich-text message is not on screen")
        XCTAssertGreaterThan(newest.frame.midY, transcript.frame.midY, "the latest rich-text message is not in the lower half")
        XCTAssertLessThan(transcript.frame.maxY - newest.frame.maxY, 140, "there is blank space below the latest rich-text message")
        XCTAssertTrue(sentStatus.isHittable, "the latest message's sent status is obscured by the composer")
        XCTAssertLessThanOrEqual(sentStatus.frame.maxY, transcript.frame.maxY + 1, "the newest message's sent status is below the transcript viewport")
    }

    func testDraggingThreadDismissesKeyboard() {
        launch(["-TetherDemoLongThread"])
        tap(element("thread.composer"))
        let keyboard = app.keyboards.firstMatch
        wait(keyboard, "the thread composer did not show the keyboard")
        let transcript = element("thread.transcript")
        let from = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.25))
        let to = transcript.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.75))
        from.press(forDuration: 0.02, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.05)
        waitGone(keyboard, "dragging the conversation did not dismiss the keyboard")
    }

    /// A long conversation opens at its newest message, not on a blank screen past the end (owner, 2026-12-01).
    func testALongConversationOpensAtItsNewestMessage() {
        launch(["-TetherDemoLongThread"])
        let newest = wait(text("The newest demo message"), "the long conversation did not open")
        let transcript = element("thread.transcript")
        XCTAssertTrue(newest.isHittable, "the newest message is not on screen")
        // Its bubble sits in the transcript's lower half, with no empty screen below it.
        XCTAssertGreaterThan(newest.frame.midY, transcript.frame.midY, "the newest message is not at the bottom")
        XCTAssertLessThan(transcript.frame.maxY - newest.frame.maxY, 140, "blank space under the newest message")
        // 300 messages: the newest 150 are drawn, the rest behind "Show earlier messages".
        XCTAssertTrue(element("thread.earlier").exists, "no Show earlier messages above the newest 150")
        // Back and open it again: same.
        goBack()
        tap(scrollTo(conversation(7)))
        let again = wait(text("The newest demo message"))
        XCTAssertTrue(again.isHittable, "the newest message is not on screen the second time")
    }

    /// With animations on, as on the phone: the conversation opened with its newest message under the composer, the
    /// field floating over the transcript's last bubble (owner, 2026-12-18). `isHittable` is no proof (it held for a
    /// bubble behind the field), so this compares frames.
    func testTheNewestMessageOpensAboveTheComposer() {
        launch(["-TetherDemoLongThread"], animated: true)
        let newest = wait(text("The newest demo message"), "the long conversation did not open")
        let composer = element("thread.composer")
        sleep(2)   // the push and the first layout settled
        XCTAssertLessThanOrEqual(newest.frame.maxY, composer.frame.minY,
                                 "the newest message \(newest.frame) is under the composer \(composer.frame)")
        // Read the older messages and come back to the end: the same.
        let transcript = element("thread.transcript")
        transcript.swipeDown(velocity: .fast)
        transcript.swipeUp(velocity: .fast)
        transcript.swipeUp(velocity: .fast)
        sleep(2)
        XCTAssertLessThanOrEqual(newest.frame.maxY, composer.frame.minY,
                                 "back at the end, the newest message \(newest.frame) is under the composer \(composer.frame)")
    }

    func testConversationRowMenu() {
        launch()
        openMessages()
        hold(conversation(2))
        wait(button("Hide Alerts"))
        XCTAssertTrue(button("Block").exists)
        XCTAssertTrue(button("Delete").exists)
        tap(button("Hide Alerts"))
        wait(conversation(2).descendants(matching: .any)["Alerts hidden"].firstMatch, "Hide Alerts did not mark the row")
    }

    func testHoldingABubbleShowsItsMenu() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        for item in ["Copy", "React", "Select Text", "Forward", "Select", "Delete"] {
            wait(button(item), "the bubble menu has no \(item)")
        }
        tap(button("Copy"))
        waitGone(button("Select Text"), "the menu did not close")
    }

    func testBubbleSelectText() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        tap(button("Select Text"))
        wait(app.navigationBars["Select Text"], "Select Text did not open")
        wait(app.textViews.firstMatch)
        XCTAssertEqual(app.textViews.firstMatch.value as? String, "We booked the table for 7:30")
        tap(app.navigationBars["Select Text"].buttons["Done"])
        waitGone(app.navigationBars["Select Text"])
    }

    func testBubbleForwardOpensComposeWithTheText() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        tap(button("Forward"))
        wait(app.navigationBars["New message"], "Forward did not open a new message")
        XCTAssertEqual(wait(element("compose.body")).value as? String, "We booked the table for 7:30")
        tap(app.navigationBars["New message"].buttons["Cancel"])
        waitGone(app.navigationBars["New message"])
    }

    func testBubbleReactAsksBeforeSending() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        tap(button("React"))
        tap(button("❤️"))
        wait(text("Send as a text message?"), "a reaction did not ask before sending a text")
        dismissDialog(text("Send as a text message?"))
    }

    func testBubbleSelectThenCopyLeavesSelection() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        tap(button("Select"))
        XCTAssertEqual(wait(element("thread.selectedCount")).label, "1 Selected")
        tap(element("pick.6"))
        XCTAssertEqual(element("thread.selectedCount").label, "2 Selected")
        XCTAssertTrue(element("thread.selection.delete").isEnabled)
        XCTAssertTrue(element("thread.selection.forward").isEnabled)
        tap(element("thread.selection.copy"))
        wait(text("Copied"))
        wait(element("thread.composer"), "Copy did not leave selection mode")
    }

    func testBubbleDeleteAsksFirst() {
        launch()
        openMessages()
        tap(conversation(1))
        hold(bubble(5))
        tap(button("Delete"))
        dismissDialog(button("Delete Message"))
        XCTAssertTrue(bubble(5).exists, "cancelling the question deleted the message")
    }

    func testOneTimeCodeCopyButton() {
        launch()
        openMessages()
        tap(scrollTo(conversation(4)))   // below the unread row on smaller screens
        tap(button("Copy code 482913"))
        wait(text("Code 482913 copied"))
    }

    func testThreadMenuAndCallButton() {
        launch()
        openMessages()
        tap(conversation(1))
        XCTAssertTrue(waitHittable(element("thread.call")).isEnabled)
        tap(element("thread.menu"))
        wait(button("Hide Alerts"))
        XCTAssertTrue(button("Block this Caller").exists)
        tap(button("Delete Conversation"))
        wait(text("This conversation will be deleted from your Android phone and all your devices."))
        dismissDialog(button("Delete Conversation"))
        XCTAssertTrue(bubble(1).exists)
    }

    func testSendingFromAConversationShowsTheBubble() {
        launch()
        openMessages()
        tap(conversation(1))
        let field = element("thread.composer")
        XCTAssertFalse(element("thread.send").exists, "Send shows on an empty field")
        tap(field)
        field.typeText("UI test hello")
        let send = wait(element("thread.send"))
        // One line: the circle sits in the middle of the field, not on its top or bottom edge.
        XCTAssertLessThanOrEqual(abs(send.frame.midY - field.frame.midY), 1.5,
                                 "Send is off the field's middle: \(send.frame) vs \(field.frame)")
        tap(send)
        wait(text("UI test hello"), "the sent text did not show")
        wait(text("Sending…"), "the sent text is not marked as sending")
    }

    func testComposeSheetSuggestsContactsAndCancels() {
        launch()
        openMessages()
        tap(element("messages.compose"))
        wait(app.navigationBars["New message"], "the compose sheet did not open")
        let to = element("compose.to")
        tap(to)
        to.typeText("Dan")
        tap(element("compose.suggestion.+15550102"))
        XCTAssertTrue(wait(element("compose.recipient")).label.contains("Daniel Brooks"), "a suggestion did not pick the contact")
        XCTAssertFalse(element("compose.send").exists, "Send shows without a message")
        tap(element("compose.recipient"))
        XCTAssertEqual(wait(element("compose.to")).value as? String ?? "", "", "tapping the recipient did not clear it for a new one")
        tap(app.navigationBars["New message"].buttons["Cancel"])
        waitGone(app.navigationBars["New message"], "Cancel did not close the sheet")
    }

    /// Link › SIM for texts: a new message to a number without a conversation starts on the setting's SIM (-textSim
    /// sets it as the Link tab does); a number with one starts on that conversation's SIM (thread 5: SIM 2).
    func testNewMessageStartsOnTheSimForTextsOrTheConversationsSim() {
        launch(["-textSim", "2"])
        openMessages()
        tap(element("messages.compose"))
        wait(app.navigationBars["New message"], "the compose sheet did not open")
        wait(element("sim.picker"), "the SIM button is missing with two SIMs")
        XCTAssertTrue(element("sim.picker").label.contains("Work"), "a new message ignored SIM for texts: \(element("sim.picker").label)")
        let to = element("compose.to")
        tap(to)
        to.typeText("+15550101")   // Sara Ahmadi's conversation: its texts came in on SIM 1
        wait(element("sim.picker"))
        XCTAssertTrue(element("sim.picker").label.contains("Personal"), "the conversation's SIM did not win: \(element("sim.picker").label)")
    }

    func testComposeDisabledWhenNotLinked() {
        launch(linked: false)
        openTab("Messages")
        wait(conversation(1))
        assertOff("messages.compose", "compose is on without the Android phone", opens: app.navigationBars["New message"])
        tap(conversation(1))
        wait(bubble(1), "an unlinked app does not open conversations")
    }
}
