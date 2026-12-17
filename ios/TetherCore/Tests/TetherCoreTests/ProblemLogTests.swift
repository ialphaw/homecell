import Foundation
import XCTest
@_spi(TetherApp) @testable import TetherCore

final class ProblemLogTests: XCTestCase {
    private func makeURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("problems.json")
    }

    func testSameProblemWithinHourIsScrubbedAndDeduplicated() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let log = ProblemLog(url: try makeURL(), clock: { now })

        let first = log.record(.error, code: "relay.connect_failed", message: "from +98 912 345 6789 to 09121234567")
        now = Date(timeIntervalSince1970: 4_599)
        let updated = log.record(.error, code: "relay.connect_failed", message: "from +98 912 345 6789 to 09121234567")

        XCTAssertEqual(first.msg, "from # to #")
        XCTAssertEqual(updated.first, 1_000_000)
        XCTAssertEqual(updated.t, 4_599_000)
        XCTAssertEqual(updated.n, 2)
        XCTAssertEqual(log.entries(), [updated])
    }

    func testSameProblemAfterDedupeWindowStartsAnotherEntry() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let log = ProblemLog(url: try makeURL(), clock: { now })
        _ = log.record(.warn, code: "relay.stall", message: "relay stalled")
        now = Date(timeIntervalSince1970: 4_601)
        _ = log.record(.warn, code: "relay.stall", message: "relay stalled")

        XCTAssertEqual(log.entries().count, 2)
        XCTAssertEqual(log.entries().map(\.n), [1, 1])
    }

    func testLogCapsEntriesAtFiveHundred() throws {
        let log = ProblemLog(url: try makeURL(), clock: { Date(timeIntervalSince1970: 1_000) })
        for i in 0..<501 {
            _ = log.record(.error, code: "test.problem", message: "failure \(i)")
        }

        let entries = log.entries()
        XCTAssertEqual(entries.count, 500)
        XCTAssertEqual(entries.first?.msg, "failure 500")
        XCTAssertEqual(entries.last?.msg, "failure 1")
    }

    func testEntriesOlderThanThirtyDaysAreRemoved() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let log = ProblemLog(url: try makeURL(), clock: { now })
        _ = log.record(.error, code: "call.failed", message: "old failure")
        now = Date(timeIntervalSince1970: 1_000 + 30 * 24 * 60 * 60 + 1)
        _ = log.record(.error, code: "call.failed", message: "new failure")

        XCTAssertEqual(log.entries().map(\.msg), ["new failure"])
    }

    func testPendingEntriesSurvivePersistenceAndConcurrentUpdates() throws {
        var now = Date(timeIntervalSince1970: 1_000)
        let url = try makeURL()
        let log = ProblemLog(url: url, clock: { now })
        _ = log.record(.error, code: "push.failed", message: "push delivery failed")
        let firstBatch = log.prepareUpload(app: "Homecell 1 (1) iOS", sent: 1_000_000)
        XCTAssertEqual(log.pendingCount, 1)

        let reloaded = ProblemLog(url: url, clock: { now })
        XCTAssertEqual(reloaded.pendingCount, 1)
        now = Date(timeIntervalSince1970: 1_100)
        _ = reloaded.record(.error, code: "push.failed", message: "push delivery failed")
        reloaded.markUploaded(firstBatch)
        XCTAssertEqual(reloaded.pendingCount, 1, "an update made after batch creation must remain pending")
        XCTAssertFalse(reloaded.isUploadDue)

        now = Date(timeIntervalSince1970: 1_000 + 24 * 60 * 60)
        let secondBatch = reloaded.prepareUpload(app: "Homecell 1 (1) iOS")
        reloaded.markUploaded(secondBatch)
        XCTAssertEqual(reloaded.pendingCount, 0)
        XCTAssertFalse(reloaded.isUploadDue)
        XCTAssertTrue(reloaded.prepareUpload(app: "Homecell 1 (1) iOS").entries.isEmpty, "heartbeats carry no pending entries")
    }

    func testUploadBodyRespectsEntryAndByteLimits() throws {
        let log = ProblemLog(url: try makeURL(), clock: { Date(timeIntervalSince1970: 1_000) })
        for i in 0..<300 {
            _ = log.record(.warn, code: "test.problem", message: "item \(i) " + String(repeating: "x", count: 220))
        }

        let batch = log.prepareUpload(app: "Homecell 1 (1) iOS")
        XCTAssertLessThanOrEqual(batch.body.count, 32 * 1024)
        XCTAssertLessThanOrEqual(batch.entries.count, 200)
        XCTAssertLessThan(batch.entries.count, 200, "the long messages should exercise the byte limit")
        XCTAssertTrue(batch.entries.allSatisfy { $0.msg.count <= 200 })
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: batch.body) as? [String: Any])
        let wireEntries = try XCTUnwrap(payload["entries"] as? [[String: Any]])
        XCTAssertEqual(wireEntries.count, batch.entries.count)
    }
}
