import XCTest
@testable import TetherCore

final class RelayExtensionTests: XCTestCase {
    private final class Port: ExtensionPort {
        let transport = "memory"
        let inCall = false
        var sent: [Data] = []
        private var nextID = 0

        func send(_ type: String, _ body: any Encodable, expectReply: Bool, re: Int?) -> Int? {
            let id: Int? = expectReply ? { nextID += 1; return nextID }() : nil
            let envelope = try! Control.encode(type, body, id: id, re: re)
            sent.append(envelope)
            return id ?? 0
        }
    }

    private func linked(_ relay: RelayExtension = RelayExtension()) throws -> (ExtensionRegistry, RelayExtension, Port, ExtensionSession) {
        let registry = ExtensionRegistry()
        try registry.register(relay)
        registry.start()
        let port = Port()
        registry.linkUp(port)
        registry.peerCaps(["\(Ext.relay)/1"])
        return (registry, relay, port, try XCTUnwrap(registry.session(for: relay)))
    }

    func testDeviceKeyValidationAndBarkURLExtraction() {
        XCTAssertEqual(RelayExtension.deviceKey(from: "abc_DEF-123"), "abc_DEF-123")
        XCTAssertEqual(RelayExtension.deviceKey(from: "https://api.day.app/abc_DEF-123/hello/world"), "abc_DEF-123")
        XCTAssertNil(RelayExtension.deviceKey(from: "https://example.com/abc_DEF-123"))
        XCTAssertNil(RelayExtension.deviceKey(from: "bad/key"))
        XCTAssertTrue(RelayExtension.isValidEncryptionKey(String(repeating: "A", count: 32)))
        XCTAssertFalse(RelayExtension.isValidEncryptionKey(String(repeating: "A", count: 31)))
        XCTAssertFalse(RelayExtension.isValidEncryptionKey(String(repeating: "é", count: 32)))
    }

    func testBarkConfigurationUsesAndroidRequestShapeAndSurfacesReply() throws {
        let (registry, relay, port, session) = try linked()
        let device = "bark_device-1", key = String(repeating: "K", count: 32)
        var result: RelayExtension.BarkResult?
        relay.onBarkResult = { result = $0 }
        let id = try XCTUnwrap(relay.sendBarkConfiguration(session, device: device, key: key))
        let request = try XCTUnwrap(port.sent.last)
        let header = try Control.header(request)
        XCTAssertEqual(header.t, "x.online.ialphaw.relay.bark")
        XCTAssertEqual(header.id, id)
        XCTAssertEqual(try ExtensionMessage(header: header, payload: request).body(RelayExtension.BarkRequest.self),
                       RelayExtension.BarkRequest(device: device, key: key))

        let response = try Control.encode(RelayExtension.barkType, RelayExtension.BarkReply(ok: false, error: "bad_key"), re: id)
        XCTAssertTrue(registry.route(try Control.header(response), response))
        XCTAssertEqual(result, RelayExtension.BarkResult(ok: false, error: "bad_key"))
    }

    func testTestPushRequestAndReplySurfaceStatusAndError() throws {
        let (registry, relay, port, session) = try linked()
        var result: RelayExtension.TestPushResult?
        relay.onTestPushResult = { result = $0 }
        let id = try XCTUnwrap(relay.sendTestPush(session))
        let request = try XCTUnwrap(port.sent.last)
        XCTAssertEqual(try Control.header(request).t, "x.online.ialphaw.relay.test")
        let requestBody = try JSONSerialization.jsonObject(with: request) as! [String: Any]
        XCTAssertEqual((requestBody["b"] as? [String: Any])?.count, 0)

        let response = try Control.encode(RelayExtension.testType,
                                          RelayExtension.TestPushReply(sent: false, status: 0, error: "timeout"), re: id)
        XCTAssertTrue(registry.route(try Control.header(response), response))
        XCTAssertEqual(result, RelayExtension.TestPushResult(sent: false, status: 0, error: "timeout"))
    }

    func testMalformedAndWrongTypeRepliesFailPendingRequests() throws {
        let (registry, relay, _, session) = try linked()
        var barkResult: RelayExtension.BarkResult?
        var testResult: RelayExtension.TestPushResult?
        relay.onBarkResult = { barkResult = $0 }
        relay.onTestPushResult = { testResult = $0 }
        let barkID = try XCTUnwrap(relay.sendBarkConfiguration(session, device: "device", key: String(repeating: "K", count: 32)))
        let testID = try XCTUnwrap(relay.sendTestPush(session))

        let malformed = Data("{\"t\":\"\(RelayExtension.barkType)\",\"re\":\(barkID),\"b\":{\"ok\":\"not-a-bool\"}}".utf8)
        XCTAssertTrue(registry.route(try Control.header(malformed), malformed))
        XCTAssertEqual(barkResult, RelayExtension.BarkResult(ok: false, error: "bad_reply"))

        let wrongType = try Control.encode(RelayExtension.barkType, RelayExtension.BarkReply(ok: true), re: testID)
        XCTAssertTrue(registry.route(try Control.header(wrongType), wrongType))
        XCTAssertEqual(testResult, RelayExtension.TestPushResult(sent: false, status: 0, error: "bad_reply"))
    }

    func testPendingRequestsTimeOut() throws {
        let (registry, relay, _, session) = try linked(RelayExtension(timeoutSeconds: 0.05))
        var barkResult: RelayExtension.BarkResult?
        var testResult: RelayExtension.TestPushResult?
        let barkTimedOut = expectation(description: "Bark request times out")
        let testTimedOut = expectation(description: "Test push request times out")
        relay.onBarkResult = {
            barkResult = $0
            if $0.error == "no_reply" { barkTimedOut.fulfill() }
        }
        relay.onTestPushResult = {
            testResult = $0
            if $0.error == "no_reply" { testTimedOut.fulfill() }
        }

        XCTAssertNotNil(relay.sendBarkConfiguration(session, device: "device", key: String(repeating: "K", count: 32)))
        XCTAssertNotNil(relay.sendTestPush(session))
        wait(for: [barkTimedOut, testTimedOut], timeout: 2)
        XCTAssertEqual(barkResult, RelayExtension.BarkResult(ok: false, error: "no_reply"))
        XCTAssertEqual(testResult, RelayExtension.TestPushResult(sent: false, status: 0, error: "no_reply"))
        registry.linkDown()
    }

    func testPendingRequestFailsWhenTheExtensionLinkGoesDown() throws {
        let (registry, relay, _, session) = try linked()
        var result: RelayExtension.TestPushResult?
        relay.onTestPushResult = { result = $0 }
        XCTAssertNotNil(relay.sendTestPush(session))
        registry.linkDown()
        XCTAssertEqual(result, RelayExtension.TestPushResult(sent: false, status: 0, error: "link_disconnected"))
    }
}
