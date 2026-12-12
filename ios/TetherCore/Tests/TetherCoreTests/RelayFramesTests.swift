import Foundation
import XCTest
@testable import TetherCore

final class RelayFramesTests: XCTestCase {
    func testParsesPeerUpAndDownWhileIgnoringOtherFrames() {
        XCTAssertEqual(RelayFrames.parse(#"{"t":"peer","up":true}"#), .peer(up: true))
        XCTAssertEqual(RelayFrames.parse(#"{"t":"peer","up":false}"#), .peer(up: false))
        XCTAssertEqual(RelayFrames.parse(#"{"t":"pong"}"#), .pong)
        XCTAssertEqual(RelayFrames.parse(#"{"t":"pushed","sent":true}"#), .ignored)
        XCTAssertEqual(RelayFrames.parse(#"{"t":"peer"}"#), .ignored)
        XCTAssertEqual(RelayFrames.parse("not json"), .ignored)
    }

    func testBuildsForegroundFrame() {
        XCTAssertEqual(RelayFrames.foregroundFrame, #"{"t":"fg"}"#)
    }

    func testReconnectBackoffCapsAtThirtySeconds() {
        let cases: [(Int, TimeInterval)] = [
            (-1, 1),
            (0, 1),
            (1, 2),
            (2, 4),
            (3, 8),
            (4, 16),
            (5, 30),
            (100, 30),
        ]
        for (attempt, expected) in cases {
            XCTAssertEqual(RelayFrames.backoffSeconds(forAttempt: attempt), expected, "attempt \(attempt)")
        }
    }
    func testHandshakeRejectRetryDelays() {
        XCTAssertEqual(RelayFrames.rejectRetryDelay(forReason: 2), 60)
        XCTAssertEqual(RelayFrames.rejectRetryDelay(forReason: 4), 5)
        XCTAssertNil(RelayFrames.rejectRetryDelay(forReason: 1))
        XCTAssertNil(RelayFrames.rejectRetryDelay(forReason: 3))
    }
}
