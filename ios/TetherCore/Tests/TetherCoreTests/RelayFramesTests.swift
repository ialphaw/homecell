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
    func testBuildsBackgroundFrame() {
        XCTAssertEqual(RelayFrames.backgroundFrame, #"{"t":"bg"}"#)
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
    func testHandshakeFailuresBackOffUntilSessionEstablished() {
        let start = Date(timeIntervalSince1970: 100)
        var retry = RelayFrames.RetryState()
        let failures: [(TimeInterval, TimeInterval)] = [(0, 1), (1, 2), (3, 4)]
        for (elapsed, delay) in failures {
            let at = start.addingTimeInterval(elapsed)
            retry = RelayFrames.retryAfterFailure(retry, at: at)
            XCTAssertEqual(retry.notBefore.timeIntervalSince(at), delay, accuracy: 0.000_001)
        }

        retry = RelayFrames.sessionEstablished()
        XCTAssertEqual(retry, RelayFrames.RetryState())
        let afterReconnect = RelayFrames.retryAfterFailure(retry, at: start.addingTimeInterval(7))
        XCTAssertEqual(afterReconnect.notBefore.timeIntervalSince(start), 8, accuracy: 0.000_001)
    }

    func testHandshakeRejectDeadlineUsesLaterOfGenericAndReasonBackoff() {
        let start = Date(timeIntervalSince1970: 100)
        let retry = RelayFrames.retryAfterFailure(RelayFrames.RetryState(), at: start, rejectReason: 2)
        XCTAssertEqual(retry.notBefore.timeIntervalSince(start), 60, accuracy: 0.000_001)
        let busy = RelayFrames.retryAfterFailure(RelayFrames.RetryState(), at: start, rejectReason: 4)
        XCTAssertEqual(busy.notBefore.timeIntervalSince(start), 5, accuracy: 0.000_001)

        let existingDeadline = RelayFrames.RetryState(attempt: 1, failureNotBefore: start.addingTimeInterval(10))
        let extended = RelayFrames.retryAfterFailure(existingDeadline, at: start, rejectReason: 4)
        XCTAssertEqual(extended.notBefore.timeIntervalSince(start), 10, accuracy: 0.000_001)
    }
    func testForegroundActivationClearsFailureBackoffButPreservesRejectDeadline() {
        let start = Date(timeIntervalSince1970: 100)
        let genericFailure = RelayFrames.retryAfterFailure(RelayFrames.RetryState(), at: start)
        let foregroundRetry = RelayFrames.foregroundActivated(genericFailure)
        XCTAssertEqual(foregroundRetry.attempt, 0)
        XCTAssertEqual(foregroundRetry.failureNotBefore, .distantPast)
        XCTAssertEqual(foregroundRetry.notBefore, .distantPast)

        let reject = RelayFrames.retryAfterFailure(RelayFrames.RetryState(), at: start, rejectReason: 2)
        let foregroundReject = RelayFrames.foregroundActivated(reject)
        XCTAssertEqual(foregroundReject.attempt, 0)
        XCTAssertEqual(foregroundReject.failureNotBefore, .distantPast)
        XCTAssertEqual(foregroundReject.rejectNotBefore, start.addingTimeInterval(60))
        XCTAssertEqual(foregroundReject.notBefore, start.addingTimeInterval(60))
    }
}
