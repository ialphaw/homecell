import CryptoKit
import Intents
import XCTest
import TetherCore
@testable import Tether

@MainActor
final class RouterTests: XCTestCase {
    let r = Router.shared

    override func setUp() async throws {
        await MainActor.run {
            AppModel.shared.resetForTests()
            let calls = AppModel.shared.calls
            calls.providerDidReset(calls.provider)
            calls.linkLost()
            AppModel.shared.showCallScreen = false
            AppModel.shared.callScreenDismissed = false
            Router.shared.dialRequest = nil; Router.shared.pairRequest = nil; Router.shared.tab = .messages; Router.shared.linkWaitTries = 1
        }
    }

    private func call(_ cid: String, _ state: String, dir: String = "in") {
        feed(AppModel.shared, wire(MsgType.callState, CallInfo(cid: cid, num: "+10000000001", state: state, dir: dir)))
    }

    /// Any web page can open tel: links: they only ask (Keypad + "Call …?"), never dial.
    func testTelLinkAsksNeverDials() {
        r.open(url: URL(string: "tel:+10000000001")!)
        XCTAssertEqual(r.dialRequest?.number, "+10000000001")
        XCTAssertEqual(r.tab, .keypad)
        XCTAssertNil(AppModel.shared.callScreen)
    }

    func testTetherDialLinkAsks() {
        r.open(url: URL(string: "tether://dial?number=%2B10000000002")!)
        XCTAssertEqual(r.dialRequest?.number, "+10000000002")
    }

    private func pairingCode() -> PairingCode {
        PairingCode(peripheralKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation,
                    token: Data(repeating: 7, count: 16), deviceName: "Test Phone")
    }

    /// The QR code opened from the Camera app: the Link tab asks "Pair with …?", nothing pairs by itself.
    func testPairLinkAsksNeverPairs() {
        let code = pairingCode()
        r.open(url: URL(string: code.link)!)
        XCTAssertEqual(r.pairRequest?.code, code)
        XCTAssertEqual(r.tab, .link)
        XCTAssertNil(r.dialRequest)
        XCTAssertFalse(AppModel.shared.isPaired)
    }

    /// The 1.1 form as a link is no URL the system opens, but a pasted tether1: code still parses elsewhere;
    /// a damaged pairing link says so and asks nothing.
    func testDamagedPairLinkShowsAnError() {
        AppModel.shared.lastError = nil
        r.open(url: URL(string: "tether://pair?c=abc")!)
        XCTAssertNil(r.pairRequest)
        XCTAssertEqual(r.tab, .link)
        XCTAssertNotNil(AppModel.shared.lastError)
        AppModel.shared.lastError = nil
    }

    func testDialLinkIsNotAPairLink() {
        r.open(url: URL(string: "tether://dial?number=%2B10000000002")!)
        XCTAssertNil(r.pairRequest)
        XCTAssertEqual(r.dialRequest?.number, "+10000000002")
    }

    /// Bark's `tether://open` push URL launches the app without creating a call or pairing request.
    func testBarkOpenLinkOnlyOpensTheApp() {
        AppModel.shared.lastError = nil
        r.open(url: URL(string: "tether://open")!)
        XCTAssertNil(r.dialRequest)
        XCTAssertNil(r.pairRequest)
        XCTAssertEqual(r.tab, .messages)
        XCTAssertNil(AppModel.shared.lastError)
    }

    func testBarkMessagesLinkSelectsMessages() {
        r.tab = .recents
        r.open(url: URL(string: "tether://messages")!)
        XCTAssertEqual(r.tab, .messages)
    }

    /// A ringing call is left to iOS's incoming-call banner: no call screen of ours over it, and the tab stays.
    func testBarkCallLinkLeavesRingingCallToIOS() async throws {
        r.tab = .contacts
        call("ring-1", "ringing")
        r.open(url: URL(string: "tether://call?cid=ring-1")!)
        XCTAssertFalse(AppModel.shared.showCallScreen)
        XCTAssertEqual(r.tab, .contacts)
        try await Task.sleep(for: .seconds(15.2))
        XCTAssertEqual(r.tab, .contacts)   // the 15 s wait ended with the ring: no later jump to Recents
    }

    func testBarkCallLinkWaitsForExactRingingCall() async throws {
        r.tab = .contacts
        r.open(url: URL(string: "tether://call?cid=ring-2")!)
        call("other-call", "ended")
        XCTAssertEqual(r.tab, .contacts)
        call("ring-2", "ringing")
        XCTAssertFalse(AppModel.shared.showCallScreen)
        try await Task.sleep(for: .seconds(15.2))
        XCTAssertEqual(r.tab, .contacts)
    }

    func testBarkCallLinkForEndedCallSelectsRecents() {
        r.open(url: URL(string: "tether://call?cid=ring-3")!)
        call("ring-3", "ended")
        XCTAssertEqual(r.tab, .recents)
        XCTAssertFalse(AppModel.shared.showCallScreen)
    }

    func testBarkCallLinkForPreviouslyEndedCallSelectsRecents() {
        call("ring-3b", "ended")
        r.tab = .contacts
        r.open(url: URL(string: "tether://call?cid=ring-3b")!)
        XCTAssertEqual(r.tab, .recents)
    }

    func testBarkCallLinkExpiresAndIgnoresLaterRing() async throws {
        r.tab = .contacts
        r.open(url: URL(string: "tether://call?cid=ring-4")!)
        try await Task.sleep(for: .seconds(15.2))
        XCTAssertEqual(r.tab, .recents)
        call("ring-4", "ringing")
        XCTAssertFalse(AppModel.shared.showCallScreen)
    }

    func testBarkCallLinkRejectsInvalidCid() {
        r.open(url: URL(string: "tether://call?cid=")!)
        r.open(url: URL(string: "tether://call?cid=" + String(repeating: "x", count: 129))!)
        call("invalid", "ringing")
        XCTAssertFalse(AppModel.shared.showCallScreen)
        XCTAssertEqual(r.tab, .messages)
    }

    /// A link without a number does nothing.
    func testLinkWithoutNumberIgnored() {
        r.open(url: URL(string: "tether://settings")!)
        XCTAssertNil(r.dialRequest)
        XCTAssertEqual(r.tab, .messages)
    }

    /// INStartCallIntent from Recents / Siri / Contacts: its first contact's handle is the number.
    func testStartCallIntentNumber() {
        let p = INPerson(personHandle: INPersonHandle(value: "+1 000 000 0003", type: .phoneNumber), nameComponents: nil,
                         displayName: "Test", image: nil, contactIdentifier: nil, customIdentifier: nil)
        XCTAssertNotNil(Router.number(from: INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown,
                                                              destinationType: .normal, contacts: [p], callCapability: .audioCall)))
        XCTAssertNil(Router.number(from: INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: nil, audioRoute: .unknown,
                                                           destinationType: .normal, contacts: [], callCapability: .audioCall)))
        XCTAssertNil(Router.number(from: nil))
    }

    /// Not linked: a call from system UI is not lost, it becomes a question on the Keypad.
    func testCallNowNotLinkedAsks() async throws {
        r.callNow("+10000000004")
        for _ in 0..<40 where r.dialRequest == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(r.dialRequest?.number, "+10000000004")
        XCTAssertEqual(r.tab, .keypad)
        XCTAssertNil(AppModel.shared.callScreen)
    }

    /// A notification tap opens the conversation.
    func testOpenThread() {
        r.open(thread: 42)
        XCTAssertEqual(r.tab, .messages)
        XCTAssertEqual(r.openThread, 42)
    }
}
