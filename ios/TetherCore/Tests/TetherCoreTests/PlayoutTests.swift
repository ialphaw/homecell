import XCTest
@testable import TetherCore

final class PlayoutTests: XCTestCase {
    private func tone(_ n: Int, amp: Double = 8000) -> [Int16] { (0..<n).map { Int16(amp * sin(Double($0) * 0.2)) } }
    /// Virtual time: pulling n samples takes n / 16 kHz, pushes are stamped with it (the arrival statistics read it).
    private var clock: UInt64 = 1_000_000_000
    private func push(_ b: PlayoutBuffer, _ pcm: [Int16]) { b.push(pcm, at: clock) }
    private func pull(_ b: PlayoutBuffer, _ n: Int) -> (real: Int, out: [Float]) {
        clock += UInt64(n) * 1_000_000_000 / 16000
        var out = [Float](repeating: 0, count: n)
        let r = out.withUnsafeMutableBufferPointer { b.pull(into: $0.baseAddress!, count: n) }
        return (r, out)
    }

    func testShortGapIsConcealedNotSilent() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640))                 // 40 ms: primes at the 40 ms target
        _ = pull(b, 640)
        let (real, out) = pull(b, 160)    // nothing queued: a 10 ms shortfall
        XCTAssertEqual(real, 0)
        XCTAssertGreaterThan(out.map(abs).max() ?? 0, 0.05, "the gap continues the last audio, faded, instead of silence")
        XCTAssertEqual(b.underruns, 0, "a short gap is not counted as an underrun")
    }

    func testLongGapRebuffersDeeper() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640)); _ = pull(b, 640)
        let before = b.target
        for _ in 0..<12 { _ = pull(b, 160) }   // 120 ms of nothing
        XCTAssertEqual(b.underruns, 1)
        XCTAssertGreaterThan(b.target, before)
        let (real, _) = pull(b, 160)
        XCTAssertEqual(real, 0, "un-primed until the target refills")
    }

    func testDriftIsDrainedInSilenceButNotInSpeech() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640)); _ = pull(b, 320)
        for _ in 0..<3 { push(b, tone(320)) }                 // speech backs up: never cut
        XCTAssertEqual(b.trimmed, 0)
        push(b, [Int16](repeating: 0, count: 320))           // a quiet frame: the excess silence is dropped
        XCTAssertGreaterThan(b.trimmed, 0)
    }

    func testDrainNeverDropsQueuedSpeech() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640)); _ = pull(b, 320)
        for _ in 0..<3 { push(b, tone(320)) }                 // 80 ms of speech queued
        let queued = 320 + 3 * 320
        push(b, [Int16](repeating: 0, count: 320))           // quiet frame over the target
        let (real, out) = pull(b, queued)
        XCTAssertEqual(real, queued, "all queued speech is still there")
        XCTAssertGreaterThan(out.suffix(320).map(abs).max() ?? 0, 0.05, "the newest speech plays, not cut by the drain")
    }

    func testAfterAGapItRefillsBeforePlaying() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640)); _ = pull(b, 640)
        _ = pull(b, 160)                                    // a 10 ms gap: concealing
        push(b, tone(160))                                   // 10 ms arrives: under half the 40 ms target
        XCTAssertEqual(pull(b, 160).real, 0, "keeps concealing while the buffer refills")
        push(b, tone(320))                                   // now 30 ms queued
        XCTAssertEqual(pull(b, 160).real, 160)
    }

    /// Concealment repeats the newest pitch period played, in order, also when the render thread took the audio in
    /// pieces shorter than 10 ms (the kept samples are shifted within their own buffer: an overlapping copy, #15): full
    /// level for 10 ms, then fading out. Until 2026-12-09 it looped the last 10 ms, a 100 Hz buzz in every gap.
    func testConcealmentRepeatsTheLastPitchPeriodAfterShortPulls() {
        let b = PlayoutBuffer(rate: 16000)
        // Loud, periodic every 100 samples (160 Hz), every sample of a period distinct (never quiet, never steered).
        let pcm = (0..<640).map { (i: Int) -> Int16 in Int16((i % 2 == 0 ? 1 : -1) * (6000 + 70 * (i % 100))) }
        push(b, pcm)
        var played: [Float] = []
        while played.count + 37 <= 640 { played += pull(b, 37).out }     // 17 pulls of 37: always the shifting path
        played += pull(b, 640 - played.count).out                          // the last 11 samples
        XCTAssertEqual(played.count, 640)
        XCTAssertEqual(played, pcm.map { Float($0) / 32768 }, "all of it played as queued")
        let (real, out) = pull(b, 480)                                     // nothing left: concealment
        XCTAssertEqual(real, 0)
        for i in 0..<480 {
            let g: Float = i < 160 ? 1 : max(0, 1 - Float(i - 160) / 800)
            XCTAssertEqual(out[i], played[540 + i % 100] * g, accuracy: 1e-5, "sample \(i) continues the waveform")
        }
    }

    /// Audio coming back after a gap is cross-faded in from the repeated period: no jump at the join.
    func testAudioAfterAGapJoinsWithoutAJump() {
        let b = PlayoutBuffer(rate: 16000)
        let wave = { (k: Int) -> [Int16] in (0..<320).map { Int16(9000 * sin(Double($0 + k * 320) * 2 * .pi / 100)) } }
        for k in 0..<3 { push(b, wave(k)) }
        var last: Float = 0
        for _ in 0..<6 { last = pull(b, 160).out[159] }                    // all 60 ms played
        let gap = pull(b, 160).out                                        // a 10 ms gap: concealed
        XCTAssertLessThan(abs(gap[0] - last), 0.05, "the gap continues the wave")
        for k in 3..<6 { push(b, wave(k)) }
        let back = pull(b, 160)
        XCTAssertEqual(back.real, 160)
        XCTAssertLessThan(abs(back.out[0] - gap[159]), 0.05, "and the audio joins it smoothly")
        for i in 1..<160 { XCTAssertLessThan(abs(back.out[i] - back.out[i - 1]), 0.08, "no click at \(i)") }
    }

    /// A quiet frame written short leaves the queue ending as the frame ended, so the next frame joins on.
    func testAQuietFrameWrittenShortEndsAsTheFrameEnded() {
        let b = PlayoutBuffer(rate: 16000)
        let hum = { (k: Int) -> [Int16] in (0..<320).map { Int16(90 * sin(Double($0 + k * 320) * 2 * .pi / 160)) } }
        for k in 0..<12 { push(b, hum(k)) }                               // 240 ms of quiet hum: drained to the target
        XCTAssertGreaterThan(b.trimmed, 0, "the quiet frames were written short")
        var queued: [Float] = []
        while b.buffered > 0 { queued += pull(b, min(160, b.buffered)).out }
        let end = Float(hum(11)[319]) / 32768
        XCTAssertNotNil(queued.last)
        XCTAssertEqual(queued.last ?? 0, end, accuracy: 1e-4, "the queue ends with the last frame's last sample")
        for i in 1..<queued.count { XCTAssertLessThan(abs(queued[i] - queued[i - 1]), 0.0005, "no jump at \(i)") }
    }

    func testShortGapsDeepenTheBufferTo250msAndCleanPlayoutShrinksIt() {
        let b = PlayoutBuffer(rate: 16000)
        push(b, tone(640)); _ = pull(b, 640)
        let start = b.target
        for _ in 0..<50 {                       // short gaps deepen the buffer up to its 250 ms cap
            _ = pull(b, 160)
            push(b, tone(1600)); _ = pull(b, 1600)
        }
        XCTAssertGreaterThan(b.target, start, "bursty arrival deepens the buffer")
        XCTAssertGreaterThan(b.target, 16000 * 120 / 1000, "the buffer can grow past the old 120 ms cap")
        XCTAssertLessThanOrEqual(b.target, 16000 * 250 / 1000)
        let deep = b.target
        for _ in 0..<700 { push(b, tone(160)); _ = pull(b, 160) }   // ~7 s without a gap
        XCTAssertLessThan(b.target, deep, "and it shrinks back once arrival is smooth")
    }
}

final class PlayoutConcealedFrameTests: XCTestCase {
    /// A lost frame filled by the decoder's concealment takes its place on the timeline: the frames after it are
    /// not taken for late ones (the arrival spread stays at the minimum).
    func testConcealedFramesKeepTheTimeline() {
        let b = PlayoutBuffer(rate: 16000)
        let frame = [Int16](repeating: 1000, count: 320)
        var t: UInt64 = 1_000_000_000
        var out = [Float](repeating: 0, count: 320)
        for k in 0..<200 {
            if k % 10 == 5 { b.push(frame, at: t, concealed: true) }      // frame k was lost: concealment instead
            else { b.push(frame, at: t) }
            out.withUnsafeMutableBufferPointer { _ = b.pull(into: $0.baseAddress!, count: 320) }
            t += 20_000_000
        }
        XCTAssertEqual(b.concealedFrames, 20)
        XCTAssertEqual(b.jitterFloor, b.minTarget)
    }
}
