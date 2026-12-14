import XCTest

/// The shared launch and lookups of the UI tests. Every test starts the app fresh with the Debug demo data
/// (App/DemoData.swift): made-up conversations, contacts and calls, never a real link, nothing saved. Waits are
/// `waitForExistence` on an element the step needs, never a fixed sleep.
class TetherUITestCase: XCTestCase {
    var app: XCUIApplication!

    /// Long enough for a cold launch on a busy CI runner; a passing step returns as soon as its element shows.
    let timeout: TimeInterval = 15

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    /// Starts the app with the demo data. `linked`: it acts as if paired and linked (-TetherDemoLinked), so what needs
    /// the Android phone is enabled; nothing is sent anywhere. `persian`: Persian, right to left.
    @discardableResult
    func launch(_ extra: [String] = [], linked: Bool = true, persian: Bool = false, animated: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        // Quiet: no notification permission alert over the screens. NoAnimations: no step waits for one to finish
        // (`animated`: keep them, for the motion tour that records the screen).
        var args = ["-TetherDemo", "-TetherDemoQuiet"]
        if !animated { args.append("-TetherDemoNoAnimations") }
        if linked { args.append("-TetherDemoLinked") }
        args += extra
        args += persian ? ["-AppleLanguages", "(fa)", "-AppleLocale", "fa_IR"]
                        : ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments = args
        app.launch()
        self.app = app
        return app
    }

    // MARK: lookups

    /// Any element with this accessibility identifier (SwiftUI gives some of them unexpected types).
    func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    func button(_ idOrLabel: String) -> XCUIElement { app.buttons[idOrLabel].firstMatch }
    func text(_ label: String) -> XCUIElement { app.staticTexts[label].firstMatch }

    /// Waits for the element and fails the test with `what` when it does not show.
    @discardableResult
    func wait(_ e: XCUIElement, _ what: String? = nil, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(e.waitForExistence(timeout: timeout), what ?? "\(e) did not appear", file: file, line: line)
        return e
    }

    /// A toolbar / navigation-bar button that must be off. Looked up as a button: on iOS 26 its identifier also matches
    /// the bar item's wrapper, which says enabled while the button is disabled. Then a tap must not bring up `opens`
    /// (the sheet, menu or dialog the button opens when on), which is what a person would notice.
    func assertOff(_ id: String, _ message: String, opens: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let b = wait(button(id), "\(id) is not on screen", file: file, line: line)
        XCTAssertFalse(b.isEnabled, message, file: file, line: line)
        // A tap on the spot, as a finger would: iOS 26 refuses to scroll a disabled bar button "to visible" for b.tap().
        b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(opens.waitForExistence(timeout: 1.5), "\(message) (a tap opened it)", file: file, line: line)
    }

    /// Waits until the element is gone (a closed sheet, a left screen).
    func waitGone(_ e: XCUIElement, _ what: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: e)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: timeout), .completed, what ?? "\(e) did not go away",
                       file: file, line: line)
    }

    /// Waits until the element can be tapped (enabled and on screen).
    func waitHittable(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let ok = expectation(for: NSPredicate(format: "exists == true AND hittable == true AND enabled == true"), evaluatedWith: e)
        XCTAssertEqual(XCTWaiter().wait(for: [ok], timeout: timeout), .completed, "\(e) never became tappable",
                       file: file, line: line)
        return e
    }

    func tap(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        waitHittable(e, file: file, line: line).tap()
    }

    // MARK: places
    func captureScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }


    /// One of the five tabs, by its English name.
    func openTab(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        tap(app.tabBars.buttons[name], file: file, line: line)
    }

    /// The Messages tab with its list on screen.
    func openMessages(file: StaticString = #filePath, line: UInt = #line) {
        openTab("Messages", file: file, line: line)
        wait(conversation(1), "the demo conversations did not show", file: file, line: line)
    }

    func conversation(_ thread: Int) -> XCUIElement { element("conversation.\(thread)") }
    func bubble(_ id: Int) -> XCUIElement { element("bubble.\(id)") }

    /// The Back button of the current navigation bar (its title is the previous screen's, so not stable).
    func goBack(file: StaticString = #filePath, line: UInt = #line) {
        tap(app.navigationBars.buttons.element(boundBy: 0), file: file, line: line)
    }

    /// True when the element exists, is hittable, and is not covered by the navigation bar or floating tab bar.
    private func isInSafeViewport(_ e: XCUIElement) -> Bool {
        guard e.exists && e.isHittable else { return false }
        let w = app.windows.firstMatch.frame
        let tabBar = app.tabBars.firstMatch
        let bottom = tabBar.exists ? tabBar.frame.minY - 8 : w.maxY - 20
        let top = w.minY + 110
        return e.frame.midY > top && e.frame.midY < bottom
    }

    /// Scrolls the screen's list up until the element is on screen (lists create rows only as they come into view).
    @discardableResult
    func scrollTo(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        var swipes = 0
        while !isInSafeViewport(e) && swipes < 18 {
            if swipes == 0, e.waitForExistence(timeout: 2), isInSafeViewport(e) { break }
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            from.press(forDuration: 0.02, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.05)
            swipes += 1
        }
        XCTAssertTrue(isInSafeViewport(e), "\(e) not found on the screen", file: file, line: line)
        return e
    }

    /// Closes a confirmation dialog without choosing: Cancel where it has one, else a tap outside it (newer iOS shows
    /// the question as a popover). `choice` is one of its buttons; the dialog must be gone afterwards.
    func dismissDialog(_ choice: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        wait(choice, "the question did not show", file: file, line: line)
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists && cancel.isHittable {
            cancel.tap()
        } else {
            let f = choice.frame, w = app.windows.firstMatch.frame
            let y = f.midY > w.midY ? w.height * 0.15 : w.height * 0.85
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: w.width / 2, dy: y)).tap()
        }
        waitGone(choice, "the question did not close", file: file, line: line)
    }

    /// Touch and hold, as a person opens a context menu.
    func hold(_ e: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        waitHittable(e, file: file, line: line).press(forDuration: 1.0)
    }
}
