import XCTest

/// Screenshot tour for UI review (not a behaviour test): visits every main screen and state with the demo data and
/// keeps one screenshot per step in the test result. Run with
/// `-only-testing:TetherUITests/ScreenTourUITests`; export with `xcrun xcresulttool export attachments`.
final class ScreenTourUITests: TetherUITestCase {

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    /// Waits briefly for an element without failing the tour when it is missing.
    @discardableResult
    private func soft(_ e: XCUIElement, _ seconds: TimeInterval = 6) -> Bool { e.waitForExistence(timeout: seconds) }

    private func softTap(_ e: XCUIElement) { if soft(e), e.isHittable { e.tap() } }

    func test01Tabs() {
        launch()
        soft(app.tabBars.firstMatch, 15)
        for tab in ["Recents", "Contacts", "Keypad", "Messages", "Link"] {
            softTap(app.tabBars.buttons[tab])
            sleep(1)
            shot("tab-\(tab)")
        }
        softTap(app.tabBars.buttons["Link"])
        app.swipeUp(); sleep(1); shot("tab-Link-2")
        app.swipeUp(); sleep(1); shot("tab-Link-3")
        app.swipeUp(); sleep(1); shot("tab-Link-4")
    }

    func test02Messages() {
        launch()
        softTap(app.tabBars.buttons["Messages"])
        sleep(1); shot("messages-list")
        softTap(conversation(1)); sleep(1); shot("messages-thread")
        launch(["-TetherDemoCompose"]); sleep(2); shot("messages-compose")
        launch(["-TetherDemoRich"]); softTap(app.tabBars.buttons["Messages"]); softTap(conversation(1)); sleep(1); shot("messages-rich")
    }

    func test03Contacts() {
        launch()
        softTap(app.tabBars.buttons["Contacts"])
        softTap(element("contact.2")); sleep(1); shot("contact-detail")
    }

    /// The call bar above the tabs: full width, then compact beside the minimized tab bar (scrolled), during a call
    /// and while an incoming call rings.
    func test04bCallBar() {
        for (name, extra) in [("call-bar", ["-TetherDemoBanner"]), ("call-bar-ringing", ["-TetherDemoBanner", "-TetherDemoRinging"])] {
            // Animations on: the tab bar only minimizes (and the bar goes compact) with them.
            launch(["-TetherDemoCall", "-TetherDemoRecents"] + extra, animated: true)
            softTap(element("incall.hide"))   // coming into the app during a call opens the call screen, like Phone
            soft(element("call.return"), 15); sleep(1); shot(name)
            // The Link tab is long enough to scroll: scrolling down minimizes the tab bar and the bar goes compact.
            softTap(app.tabBars.buttons["Link"]); sleep(1)
            for _ in 0..<2 {   // slow finger drags, like a real scroll (fast flicks don't minimize the tab bar)
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
            }
            sleep(2); shot(name + "-compact")
        }
    }

    func test04Calls() {
        launch(["-TetherDemoCall", "-TetherDemoRinging"]); soft(element("incall.accept"), 15); sleep(1); shot("call-ringing")
        launch(["-TetherDemoCall"]); soft(element("incall.end"), 15); sleep(1); shot("call-active")
        softTap(element("incall.keypad")); sleep(1); shot("call-keypad")
        launch(["-TetherDemoCall", "-TetherDemoDialing"]); soft(element("incall.end"), 15); sleep(1); shot("call-dialing")
        launch(["-TetherDemoCall", "-TetherDemoRoutes"]); soft(element("incall.end"), 15)
        softTap(element("incall.speaker")); sleep(1); shot("call-audio-menu")
        launch(["-TetherDemoCall", "-TetherDemoBusy"]); sleep(3); shot("call-busy")
        launch(["-TetherDemoCall", "-TetherDemoCallFailed"]); sleep(3); shot("call-failed")
    }

    func test05LinkStates() {
        launch()
        softTap(app.tabBars.buttons["Link"])
        soft(element("link.peer"), 15)
        sleep(2); shot("link-settings")
        for (id, name) in [
            ("link.calls", "link-calls"),
            ("link.messages", "link-messages"),
            ("link.contacts", "link-contacts"),
            ("link.internet", "link-internet"),
            ("link.phoneTools", "link-phone-tools"),
            ("link.notifications", "link-notifications"),
            ("link.callAudio", "link-call-audio"),
            ("link.advanced", "link-advanced")
        ] {
            tap(scrollTo(element(id)))
            sleep(1); shot(name)
            goBack()
        }
        launch(["-TetherDemoSearching"]); sleep(3); shot("link-searching")
        launch(["-TetherDemoPair"], linked: false); sleep(3); shot("link-pair")
        launch(["-TetherDemoPairManual"], linked: false); sleep(3); shot("link-pair-manual")
        launch(["-TetherDemoPhoneTools"]); sleep(3); shot("link-phone-tools")
        launch(["-TetherDemoReport"]); sleep(3); shot("link-report")
        launch(["-TetherDemoNoWifi"]); sleep(3); shot("link-nowifi")
        launch([], linked: false); sleep(3); shot("link-onboarding")
    }

    func test06Persian() {
        launch(persian: true)
        soft(app.tabBars.firstMatch, 15)
        for i in 0..<5 {
            let b = app.tabBars.buttons.element(boundBy: i)
            if b.exists { b.tap(); sleep(1); shot("fa-tab-\(i)") }
        }
        softTap(app.tabBars.buttons["antenna.radiowaves.left.and.right"])
        let internet = element("link.internet")
        if internet.exists {
            tap(scrollTo(internet))
            sleep(1); shot("fa-link-internet")
            goBack()
        }

        let tabButtons = app.tabBars.firstMatch.buttons
        for index in 0..<tabButtons.count {
            tabButtons.element(boundBy: index).tap()
            if element("contacts.list").isHittable {
                tap(scrollTo(element("contact.2")))
                wait(element("contact.detail"))
                sleep(1)
                shot("fa-contact-detail")
                goBack()
                break
            }
        }
        for index in 0..<tabButtons.count {
            tabButtons.element(boundBy: index).tap()
            if element("key.1").isHittable {
                sleep(1)
                shot("fa-keypad")
                break
            }
        }

        launch(["-TetherDemoMessages"], persian: true)
        let tabs = app.tabBars.firstMatch.buttons
        for index in 0..<tabs.count {
            tabs.element(boundBy: index).tap()
            if element("messages.list").waitForExistence(timeout: 2) { break }
        }
        sleep(1); shot("fa-messages-list")
        softTap(conversation(1)); sleep(1); shot("fa-messages-thread")

        launch(["-TetherDemoCompose"], persian: true)
        sleep(2); shot("fa-messages-compose")

        launch(["-TetherDemoRich"], persian: true)
        if !soft(bubble(16), 2) {
            let richTabs = app.tabBars.firstMatch.buttons
            for index in 0..<richTabs.count {
                richTabs.element(boundBy: index).tap()
                if element("messages.list").waitForExistence(timeout: 2) { break }
            }
            softTap(conversation(1))
        }
        soft(bubble(16), 10); sleep(1); shot("fa-messages-rich")
        launch(["-TetherDemoCall"], persian: true); sleep(3); shot("fa-call-active")
        launch([], linked: false, persian: true); sleep(2); shot("fa-link-onboarding")
    }
}

/// Motion tour for UI review (not a behaviour test): runs common interactions with animations on while the screen is
/// recorded (`xcrun simctl io <device> recordVideo`). Each step prints `MOTION <epoch seconds> <name>` so the frames
/// of that transition can be cut from the video.
final class MotionTourUITests: TetherUITestCase {

    override func setUpWithError() throws { continueAfterFailure = true }

    private func mark(_ name: String) { print("MOTION \(Date().timeIntervalSince1970) \(name)") }

    /// Marks the step, runs it, then leaves the screen still so the next step starts from rest.
    private func step(_ name: String, _ body: () -> Void) {
        mark(name); body(); Thread.sleep(forTimeInterval: 2)
    }

    private func tapIfThere(_ e: XCUIElement) { if e.waitForExistence(timeout: 6), e.isHittable { e.tap() } }

    func testMotion() {
        launch(animated: true)
        _ = app.tabBars.firstMatch.waitForExistence(timeout: 15); sleep(2)
        for tab in ["Contacts", "Keypad", "Messages", "Link", "Recents"] {
            step("tab-\(tab)") { tapIfThere(app.tabBars.buttons[tab]) }
        }
        step("recents-missed") { tapIfThere(app.buttons["Missed"]) }
        step("recents-all") { tapIfThere(app.buttons["All"]) }
        step("recents-scroll") { app.swipeUp() }
        step("tab-Messages-2") { tapIfThere(app.tabBars.buttons["Messages"]) }
        step("thread-push") { tapIfThere(conversation(1)) }
        step("thread-pop") { goBack() }
        step("messages-scroll") { app.swipeUp() }
        step("tab-Contacts-2") { tapIfThere(app.tabBars.buttons["Contacts"]) }
        step("contact-push") { tapIfThere(element("contact.2")) }
        step("contact-pop") { goBack() }
        step("tab-Keypad-2") { tapIfThere(app.tabBars.buttons["Keypad"]) }
        step("keypad-press") { for d in ["5", "5", "5"] { tapIfThere(app.buttons[d]) } }
        step("tab-Link-2") { tapIfThere(app.tabBars.buttons["Link"]) }
        step("link-scroll") { app.swipeUp(); app.swipeUp() }
        launch(["-TetherDemoCall"], animated: true); sleep(3)
        step("call-keypad-open") { tapIfThere(element("incall.keypad")) }
        step("call-keypad-press") { for d in ["1", "2"] { tapIfThere(app.buttons[d]) } }
        step("call-keypad-hide") { tapIfThere(app.buttons["Hide"]) }
        step("call-minimize") { tapIfThere(app.buttons.element(boundBy: 0)) }
        mark("end")
    }
    /// The call screen: every button, the audio route menu, minimise and return, hang-up, and the other call states.
    func testMotionRoutes() {
        launch(["-TetherDemoCall", "-TetherDemoRoutes"], animated: true); sleep(4)
        let audio = app.buttons["Audio"].firstMatch
        step("routes-open") { tapIfThere(audio) }
        step("routes-pick") { tapIfThere(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Headset'")).firstMatch) }
        step("routes-open-2") { tapIfThere(audio) }
        step("routes-speaker") { tapIfThere(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Speaker'")).firstMatch) }
        step("routes-open-3") { tapIfThere(audio) }
        step("routes-dismiss") { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap() }
        mark("end")
    }

    /// The call bar while pages with no tab bar push and pop (a conversation, a contact), then the call screen's buttons.
    func testMotionCallBarNav() {
        launch(["-TetherDemoCall", "-TetherDemoBanner", "-TetherDemoMessages"], animated: true); sleep(4)
        if element("incall.hide").waitForExistence(timeout: 2) { element("incall.hide").tap(); sleep(2) }
        step("bar-thread-push") { tapIfThere(conversation(1)) }
        step("bar-thread-pop") { goBack() }
        step("bar-tab-contacts") { tapIfThere(app.tabBars.buttons["Contacts"]) }
        step("bar-contact-push") { tapIfThere(element("contact.2")) }
        step("bar-contact-pop") { goBack() }
        step("bar-return") { tapIfThere(element("call.return")) }
        for id in ["mute", "contacts"] {
            step("btn-\(id)") { tapIfThere(element("incall.\(id)")) }
            if id == "contacts" { step("btn-return") { tapIfThere(element("call.return")) } }
        }
        step("btn-keypad") { tapIfThere(element("incall.keypad")) }
        step("btn-keypad-hide") { tapIfThere(element("incall.keypad.hide")) }
        mark("end")
    }

    /// Each call button held down as a finger does (an XCUITest tap releases at once, which hid the press motion).
    func testMotionPressHold() {
        launch(["-TetherDemoCall"], animated: true); sleep(4)
        for id in ["mute", "speaker", "hold", "mute", "keypad"] {
            step("hold-\(id)") {
                let e = element("incall.\(id)")
                if e.waitForExistence(timeout: 6) { e.press(forDuration: 0.8) }
            }
        }
        step("hold-digit") {
            let e = element("dtmf.5")
            if e.waitForExistence(timeout: 6) { e.press(forDuration: 0.8) }
        }
        mark("end")
    }

    func testMotionCall() {
        launch(["-TetherDemoCall", "-TetherDemoDialing"], animated: true); sleep(4)
        mark("call-dialing-idle"); sleep(2)
        launch(["-TetherDemoCall"], animated: true); sleep(4)
        for id in ["speaker", "speaker", "mute", "mute", "hold", "hold"] {
            step("call-\(id)") { tapIfThere(element("incall.\(id)")) }
        }
        step("call-keypad-open") { tapIfThere(element("incall.keypad")) }
        step("call-keypad-press") { for d in ["1", "2", "3"] { tapIfThere(app.buttons[d]) } }
        step("call-keypad-hide") { tapIfThere(element("incall.keypad.hide")) }
        step("call-contacts") { tapIfThere(element("incall.contacts")) }
        step("call-contacts-close") { app.swipeDown(velocity: .fast) }
        step("call-hide") { tapIfThere(element("incall.hide")) }
        step("call-return") { tapIfThere(element("call.return")) }
        step("call-end") { tapIfThere(element("incall.end")) }
        launch(["-TetherDemoCall", "-TetherDemoRoutes"], animated: true); sleep(4)
        let audio = app.buttons["Audio"].firstMatch
        step("call-routes-open") { tapIfThere(audio) }
        step("call-routes-pick") { tapIfThere(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'AirPods' OR label CONTAINS[c] 'iPhone'")).firstMatch) }
        step("call-routes-open-2") { tapIfThere(audio) }
        step("call-routes-speaker") { tapIfThere(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Speaker'")).firstMatch) }
        launch(["-TetherDemoCall", "-TetherDemoBusy"], animated: true); mark("call-busy"); sleep(5)
        launch(["-TetherDemoCall", "-TetherDemoCallFailed"], animated: true); mark("call-failed"); sleep(5)
        mark("end")
    }
}

