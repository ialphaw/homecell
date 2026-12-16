import XCTest
@testable import TetherCore

final class LiveAudioWindowTests: XCTestCase {
    /// Frames every 20 ms from [start] for [count] frames.
    private func steady(_ w: inout LiveAudioWindow, from start: Int64, count: Int) {
        for i in 0..<count { w.frame(at: start + Int64(i) * 20, lost: 0) }
    }

    func testNoFramesYetIsNotJudged() {
        var w = LiveAudioWindow()
        let s = w.snapshot(at: 5_000)
        XCTAssertEqual(s.lossFraction, 0)
        XCTAssertNil(s.worstGapMs)
    }

    /// An old bad stretch leaves the window once it is more than three seconds back: the warning does not stick.
    func testOldLossAndGapAgeOut() {
        var w = LiveAudioWindow()
        steady(&w, from: 0, count: 10)
        w.frame(at: 2_000, lost: 30)          // 1.8 s gap and 30 frames lost
        var s = w.snapshot(at: 2_010)
        XCTAssertGreaterThan(s.lossFraction, 0.5)
        XCTAssertEqual(s.worstGapMs ?? 0, 1_820, accuracy: 0.1)
        steady(&w, from: 2_020, count: 200)   // four clean seconds
        s = w.snapshot(at: 6_020)
        XCTAssertEqual(s.lossFraction, 0)
        XCTAssertEqual(s.worstGapMs ?? 0, 20, accuracy: 0.1)
    }

    /// A silence still going on shows as a growing gap, without waiting for the next frame.
    func testOngoingSilenceCounts() {
        var w = LiveAudioWindow()
        steady(&w, from: 0, count: 50)
        XCTAssertEqual(w.snapshot(at: 980 + 2_000).worstGapMs ?? 0, 2_000, accuracy: 0.1)
    }

    func testLossFractionOverTheWindow() {
        var w = LiveAudioWindow()
        steady(&w, from: 0, count: 95)
        w.frame(at: 1_900, lost: 5)            // 96 frames received, 5 lost
        XCTAssertEqual(w.snapshot(at: 1_900).lossFraction, 5.0 / 101.0, accuracy: 1e-9)
    }
}
