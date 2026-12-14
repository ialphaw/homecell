import XCTest

/// The Link tab: link status, the Android phone's switches, VPN, phone tools, call audio, other-app calling, the
/// block list, the Link log, the problem report, pairing (scanner, manual code) and unpairing.
final class LinkUITests: TetherUITestCase {

    func testLinkedSectionsRender() {
        launch()
        openTab("Link")
        wait(element("link.list"))
        wait(text("Connected over L2CAP"), "no link state")
        wait(text("Battery"), "no Phone section")
        tap(scrollTo(element("link.internet")))
        for s in ["Mobile data", "Wi-Fi hotspot", "Bluetooth tethering", "Airplane mode"] {
            let toggle = scrollTo(app.switches[s])
            XCTAssertTrue(toggle.isEnabled, "\(s) is off while linked")
        }
        scrollTo(app.switches["Share VPN"])
        goBack()
        tap(scrollTo(element("link.contacts")))
        scrollTo(app.switches["Show calls in the Phone app"])
        goBack()
        tap(scrollTo(element("link.calls")))
        scrollTo(element("link.blocked"))
        goBack()
        tap(scrollTo(element("link.callAudio")))
        XCTAssertTrue(scrollTo(element("link.audioHelper")).label.contains("Audio helper"))
        goBack()
        tap(scrollTo(element("link.advanced")))
        scrollTo(element("link.log"))
        scrollTo(element("link.report"))
        scrollTo(element("link.pairAgain"))
        scrollTo(element("link.unpair"))
    }

    func testDataSimAndNetworkPickers() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.internet")))
        let sim = scrollTo(element("link.dataSim"))
        XCTAssertTrue(sim.isEnabled)
        XCTAssertTrue(scrollTo(element("link.network.0")).isEnabled)
    }

    /// SIM for calls (#81): shown with two SIMs, the phone's default until the owner picks something else.
    func testSimForCallsSetting() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.calls")))
        let row = scrollTo(element("link.callSim"))
        XCTAssertTrue(row.isEnabled)
        XCTAssertTrue(row.label.contains("Phone's default") || (row.value as? String) == "Phone's default", "\(row.label)")
    }

    /// SIM for texts: shown with two SIMs, the phone's default until the owner picks something else.
    func testSimForTextsSetting() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.messages")))
        let row = scrollTo(element("link.textSim"))
        XCTAssertTrue(row.isEnabled)
        XCTAssertTrue(row.label.contains("Phone's default") || (row.value as? String) == "Phone's default", "\(row.label)")
    }

    func testShareVPNShowsTheProxySteps() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.internet")))
        tap(scrollTo(button("Use it on this iPhone")))
        scrollTo(text("http://10.123.181.251:8118/proxy.pac"))
    }

    func testPhoneTools() {
        launch(["-TetherDemoPhoneTools"])
        wait(app.navigationBars["Phone Tools"], "the Phone Tools subpage did not open")
        scrollTo(text("Your balance is 12.40. Valid until 30 Dec."))
        let code = scrollTo(app.textFields["*123#"])
        let send = app.buttons.matching(NSPredicate(format: "label == 'Send'")).firstMatch
        XCTAssertFalse(send.isEnabled, "Send is on without a code")
        tap(code)
        code.typeText("*140#")
        XCTAssertTrue(send.isEnabled, "Send is off for a valid code")
        XCTAssertTrue(scrollTo(app.switches["Find phone"]).isEnabled)
        scrollTo(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ringer'")).firstMatch)
    }

    func testCallAudioSection() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.callAudio")))
        XCTAssertTrue(scrollTo(element("link.audioHelper")).label.contains("Audio helper"))
        scrollTo(element("link.phoneMic"))
        XCTAssertTrue(scrollTo(button("Run call-audio self-test")).isEnabled)
    }

    func testFirstCallRecordsOnlyTheChecksYouConfirm() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.callAudio")))
        tap(scrollTo(element("link.firstCall")))
        wait(text("The audio helper is running. Try a call to check audio in both directions."))
        func confirm(_ id: Int) {
            let row = scrollTo(app.switches["firstCall.check.\(id)"])
            // XCTest's Switch frame includes the label. Tap the actual switch at the trailing edge.
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            XCTAssertEqual(row.value as? String, "1", "check \(id) was not confirmed")
        }
        confirm(1)
        confirm(2)
        scrollTo(text("Mark each check that worked in your call."))
        confirm(4)
        scrollTo(text("Locked-screen ringing and two-way audio confirmed in your test."))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "First call - English"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        goBack()
        tap(scrollTo(element("link.firstCall")))
        scrollTo(text("Locked-screen ringing and two-way audio confirmed in your test."))
        tap(scrollTo(button("firstCall.clear")))
        scrollTo(text("Mark each check that worked in your call."))
    }

    func testFirstCallExplainsMissingWiFiInPersian() {
        launch(["-TetherDemoNoWifi"], persian: true)
        openTab("اتصال")
        tap(scrollTo(element("link.callAudio")))
        tap(scrollTo(element("link.firstCall")))
        wait(app.navigationBars["آزمایش اولین تماس"])
        wait(text("برای راه‌اندازی ابزار کمکی صدا، گوشی سیم‌کارت‌دار را به وای‌فای وصل کنید."))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "First call - Persian"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testBlockedContactsList() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.calls")))
        tap(scrollTo(element("link.blocked")))
        wait(app.navigationBars["Blocked Contacts"])
        wait(text("Bank"), "a blocked contact is missing")
        wait(text("+15550199"), "a blocked number is missing")
        hold(text("+15550199"))
        wait(button("Unblock"))
    }

    func testLinkLog() {
        launch(["-TetherDemoReport"])
        // -TetherDemoReport opens the report after a moment; go back to the tab's list first.
        wait(element("report.text"))
        goBack()
        tap(scrollTo(element("link.advanced")))
        tap(scrollTo(element("link.log")))
        wait(app.navigationBars["Link log"])
        wait(element("linklog.text"))
        XCTAssertTrue(element("linklog.text").label.contains("session up over l2cap"), "the Link log does not show the link's events")
    }

    func testProblemReportIsBuiltAndScrubbed() {
        launch(["-TetherDemoReport"])
        let report = wait(element("report.text"), "the problem report was not built")
        XCTAssertFalse(report.label.contains("+15550101"), "the problem report holds a phone number")
        XCTAssertFalse(report.label.contains("00:11:22:33:44:55"), "the problem report holds a Bluetooth address")
        tap(element("report.copy"))
        wait(text("Copied"))
    }

    func testProblemReportFromTheLinkTab() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.advanced")))
        tap(scrollTo(element("link.report")))
        wait(element("report.text"), "Send a problem report did not open the report")
    }

    func testUnpairAsksFirst() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.advanced")))
        tap(scrollTo(element("link.unpair")))
        wait(text("Forget the Android phone and delete synced data from this iPhone?"))
        dismissDialog(app.buttons.matching(NSPredicate(format: "label == 'Unpair' AND identifier != 'link.unpair'")).firstMatch)
        XCTAssertTrue(element("link.unpair").exists, "cancelling unpaired anyway")
    }

    func testPairAgainOpensTheScanner() {
        launch()
        openTab("Link")
        tap(scrollTo(element("link.advanced")))
        tap(scrollTo(element("link.pairAgain")))
        wait(app.navigationBars["Scan Pairing Code"], "Pair again did not open the scanner")
        tap(element("pairing.cancel"))
        waitGone(app.navigationBars["Scan Pairing Code"])
    }

    // MARK: not paired

    func testPairingSearchOffersHelp() {
        launch(["-TetherDemoSearching"])
        openTab("Link")
        wait(text("Searching…"))
        wait(text("Searching for Android phone…"))
        wait(text("Open Homecell on the Android phone and check that Bluetooth is enabled on both devices."))
        XCTAssertFalse(text("Out of reach").exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Pairing search - English"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testPairingSearchOffersHelpInPersian() {
        launch(["-TetherDemoSearching"], persian: true)
        openTab("اتصال")
        wait(text("در حال جست‌وجو…"))
        wait(text("در حال جست‌وجوی گوشی اندرویدی…"))
        wait(text("هوم‌سل را روی گوشی اندرویدی باز کنید و مطمئن شوید بلوتوث هر دو دستگاه روشن است."))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Pairing search - Persian"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testSetupGuideWhenNotPaired() {
        launch(linked: false)
        // Not paired: the app starts on the Link tab with the setup steps.
        wait(text("Connect your Android phone"), "no setup guide on first launch")
        wait(element("link.scan"))
        scrollTo(text("Set up Homecell on Android"))
        scrollTo(text("Show the pairing code"))
        scrollTo(text("Scan with this device"))
        XCTAssertFalse(element("link.unpair").exists, "Unpair shows while not paired")
    }

    func testScannerAndManualCode() {
        launch(linked: false)
        tap(wait(element("link.scan")))
        wait(app.navigationBars["Scan Pairing Code"], "Scan Pairing Code did not open")
        // The Simulator has no camera.
        wait(text("Camera not available"))
        tap(element("pairing.manual"))
        wait(app.navigationBars["Enter Code Manually"])
        assertOff("pairing.manual.pair", "Pair is on without a code", opens: element("pairing.manual.error"))
        let field = element("pairing.code")
        tap(field)
        field.typeText("not a code")
        tap(element("pairing.manual.pair"))
        wait(element("pairing.manual.error"), "a wrong code was not refused")
        tap(element("pairing.manual.cancel"))
        waitGone(app.navigationBars["Enter Code Manually"])
        tap(element("pairing.cancel"))
        waitGone(app.navigationBars["Scan Pairing Code"])
        wait(element("link.scan"))
    }

    func testSwitchesOffWhenNotLinked() {
        launch(["-TetherDemoSearching"])
        openTab("Link")
        tap(scrollTo(element("link.internet")))
        let data = scrollTo(app.switches["Mobile data"])
        XCTAssertFalse(data.isEnabled, "Mobile data can be switched without the Android phone")
    }

    func testStatusPillShowsAccessibleQualityWhenConnected() {
        launch()
        openTab("Recents")
        let badge = wait(element("link.badge"), "the navigation status pill did not appear")
        XCTAssertTrue(badge.label.contains("Connection: Excellent"), "the quality label is missing: \(badge.label)")
        captureScreenshot("status-pill-with-bars")
    }

    func testStatusPillShowsConnectingDuringCallGrace() {
        launch(["-TetherDemoCall", "-TetherDemoReconnecting"])
        tap(element("incall.hide"))
        let badge = wait(element("link.badge"), "the navigation status pill did not appear")
        XCTAssertTrue(badge.label.contains("Connecting…"), "the drop was not reflected in the pill: \(badge.label)")
        XCTAssertFalse(badge.label.contains("Connected"), "the pill kept showing Connected after the drop")
    }
}
