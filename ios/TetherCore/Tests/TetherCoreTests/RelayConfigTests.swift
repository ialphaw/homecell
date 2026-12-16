import Foundation
import XCTest
@testable import TetherCore

final class RelayConfigTests: XCTestCase {
    private let room = String(repeating: "r", count: 22)
    private let clientSecret = String(repeating: "c", count: 43)

    private func param(baseURL: String = "https://bridge.ialphaw.online",
                       room: String? = nil,
                       clientSecret: String? = nil) -> String {
        Data("\(baseURL)|\(room ?? self.room)|\(clientSecret ?? self.clientSecret)".utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func pairingCode() -> PairingCode {
        PairingCode(peripheralKey: Data([0x04] + Array(repeating: 0x11, count: 64)),
                    token: Data(repeating: 0x22, count: 16), deviceName: "Android")
    }

    func testParsesAndroidBase64URLParam() throws {
        let config = try XCTUnwrap(RelayConfig.parse(param: param()))

        XCTAssertEqual(config.baseURL, "https://bridge.ialphaw.online")
        XCTAssertEqual(config.room, room)
        XCTAssertEqual(config.clientSecret, clientSecret)
    }
    func testLegacyRelayURLHasUnpinnedEndpoint() throws {
        let config = try XCTUnwrap(RelayConfig.parse(param: param(baseURL: "https://bridge.ialphaw.online/")))

        XCTAssertEqual(config.endpointURL, "https://bridge.ialphaw.online")
        XCTAssertNil(config.certPin)
        XCTAssertEqual(config.webSocketURL?.absoluteString,
                       "wss://bridge.ialphaw.online/v1/rooms/\(room)/ws?role=client")
    }

    func testPinnedRelayURLKeepsPinOnlyInConfiguration() throws {
        let pin = String(repeating: "A", count: 43)
        let config = try XCTUnwrap(RelayConfig.parse(
            param: param(baseURL: "https://203.0.113.10:443/#sha256=\(pin)")))

        XCTAssertEqual(config.baseURL, "https://203.0.113.10:443/#sha256=\(pin)")
        XCTAssertEqual(config.endpointURL, "https://203.0.113.10:443")
        XCTAssertEqual(config.certPin, pin)
        XCTAssertEqual(config.webSocketURL?.absoluteString,
                       "wss://203.0.113.10:443/v1/rooms/\(room)/ws?role=client")
        XCTAssertFalse(config.webSocketURL?.absoluteString.contains(pin) ?? true)
    }

    func testRejectsMalformedRelayURLFragments() {
        let validPin = String(repeating: "A", count: 43)
        let invalidBaseURLs = [
            "https://relay.example#",
            "https://relay.example#sha256=" + String(repeating: "A", count: 42),
            "https://relay.example#sha256=" + String(repeating: "A", count: 42) + "!",
            "https://relay.example#sha256=" + validPin + "=",
            "https://relay.example#SHA256=" + validPin,
            "https://relay.example#sha256=" + validPin + "#extra",
        ]

        for baseURL in invalidBaseURLs {
            XCTAssertNil(RelayConfig.parse(param: param(baseURL: baseURL)), "accepted \(baseURL)")
        }
    }

    func testPinMatchesSHA256Base64URLVector() {
        XCTAssertEqual(RelayPinning.pin(forCertificateDER: Data("abc".utf8)),
                       "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0")
    }

    func testBuildsWebSocketURLForHTTPSAndLocalHTTP() throws {
        let hosted = try XCTUnwrap(RelayConfig.parse(param: param()))
        let local = try XCTUnwrap(RelayConfig.parse(param: param(baseURL: "http://127.0.0.1:8787")))

        XCTAssertEqual(hosted.webSocketURL?.absoluteString,
                       "wss://bridge.ialphaw.online/v1/rooms/\(room)/ws?role=client")
        XCTAssertEqual(local.webSocketURL?.absoluteString,
                       "ws://127.0.0.1:8787/v1/rooms/\(room)/ws?role=client")
    }

    func testRejectsInvalidRoomAndNonHTTPURL() {
        XCTAssertNil(RelayConfig.parse(param: param(room: String(repeating: "r", count: 21))))
        XCTAssertNil(RelayConfig.parse(param: param(room: "r" + String(repeating: "!", count: 21))))
        XCTAssertNil(RelayConfig.parse(param: param(baseURL: "ftp://bridge.ialphaw.online")))
        XCTAssertNil(RelayConfig.parse(param: param(clientSecret: String(repeating: "c", count: 42))))
        XCTAssertNil(RelayConfig.parse(param: param(clientSecret: "!" + String(repeating: "c", count: 42))))
    }

    func testPairingLinkCarriesRelayWithoutChangingLegacyCodes() throws {
        let legacy = pairingCode()
        let oldCode = try XCTUnwrap(PairingCode.parse(legacy.string))
        let oldLink = try XCTUnwrap(PairingCode.parse(legacy.link))
        XCTAssertNil(oldCode.relay)
        XCTAssertNil(oldLink.relay)
        XCTAssertEqual(oldCode.string, legacy.string)
        XCTAssertEqual(oldCode.link, legacy.link)

        let parsed = try XCTUnwrap(PairingCode.parse(legacy.link + "&r=" + param()))
        XCTAssertEqual(parsed.relay, RelayConfig(baseURL: "https://bridge.ialphaw.online",
                                                 room: room,
                                                 clientSecret: clientSecret))
    }

    func testRelayConfigDescriptionsRedactClientSecret() {
        let config = RelayConfig(baseURL: "https://bridge.ialphaw.online", room: room, clientSecret: clientSecret)
        let description = String(describing: config)
        let debugDescription = String(reflecting: config)

        for text in [description, debugDescription] {
            XCTAssertTrue(text.contains("https://bridge.ialphaw.online"))
            XCTAssertTrue(text.contains(room))
            XCTAssertTrue(text.contains("<redacted>"))
            XCTAssertFalse(text.contains(clientSecret))
        }
    }
}
