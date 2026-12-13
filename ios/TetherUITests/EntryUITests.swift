import XCTest

/// Ways into the app from outside: tel: / tether:// call links (other apps, Shortcuts) and the pairing link the
/// Camera app opens. Links never dial or pair by themselves: the owner confirms.
final class EntryUITests: TetherUITestCase {

    func testTelLinkAsksBeforeCallingAndCancelLeavesTheNumberInTheKeypad() {
        launch(["-TetherDemoOpen", "tel:+15550101"])
        let alert = wait(app.alerts.firstMatch, "a tel: link did not ask before calling")
        XCTAssertEqual(alert.label, "Call Sara Ahmadi?")
        XCTAssertTrue(alert.buttons["Call"].exists)
        tap(alert.buttons["Cancel"])
        waitGone(app.alerts.firstMatch)
        wait(element("keypad.number"))
        XCTAssertEqual(element("keypad.number").label.filter(\.isNumber), "15550101", "the number is not left in the Keypad")
        XCTAssertFalse(element("incall.end").exists, "a link dialed without a tap")
    }

    func testTelLinkCallOpensTheCallScreen() {
        launch(["-TetherDemoOpen", "tether://dial?number=%2B15550102"])
        let alert = wait(app.alerts.firstMatch)
        XCTAssertEqual(alert.label, "Call Daniel Brooks?")
        tap(alert.buttons["Call"])
        wait(element("incall.end"), "Call in the question did not start the call")
    }

    /// Link › SIM for calls › Ask every time (#81): after Call in the link's question, which SIM.
    func testTelLinkWithAskEveryTimeAsksForTheSim() {
        launch(["-TetherDemoOpen", "tel:+15550102", "-callSim", "ask"])
        tap(wait(app.alerts.firstMatch).buttons["Call"])
        wait(text("Choose the SIM for this call."), "Ask every time did not ask after the link's question")
        tap(button("SIM 1 · Personal"))
        wait(element("incall.end"), "choosing a SIM did not start the call")
    }

    func testTelLinkWhileNotLinkedOffersTheKeypad() {
        launch(["-TetherDemoOpen", "tel:+15550103"], linked: false)
        let alert = wait(app.alerts.firstMatch)
        XCTAssertTrue(alert.buttons["Show in Keypad"].exists, "an unlinked app offers to call")
        tap(alert.buttons["Show in Keypad"])
        wait(element("keypad.number"))
        XCTAssertEqual(element("keypad.number").label.filter(\.isNumber), "15550103")
    }

    func testPairingLinkAsksBeforePairing() {
        // A well-formed made-up code: key 0x04 + 64 bytes, a 16-byte token, the name "Test Phone".
        let key = Data([0x04] + [UInt8](repeating: 7, count: 64))
        let token = Data(repeating: 9, count: 16)
        let link = "tether://pair?c=" + [key, token, Data("Test Phone".utf8)].map(Self.base64URL).joined(separator: ".")
        launch(["-TetherOpenURL", link], linked: false)
        let alert = wait(app.alerts.firstMatch, "a pairing link did not ask")
        XCTAssertEqual(alert.label, "Pair with Test Phone?")
        tap(alert.buttons["Cancel"])
        waitGone(app.alerts.firstMatch)
        wait(element("link.scan"), "cancelling paired anyway")
    }

    func testBrokenPairingLinkSaysSo() {
        launch(["-TetherOpenURL", "tether://pair?c=abc"], linked: false)
        let toast = wait(element("toast.error"), "a broken pairing link did not show an error")
        XCTAssertEqual(toast.label, "That pairing code is incomplete. Show a new code on the Android phone and scan it again.")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
