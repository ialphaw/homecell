import Foundation

/// Fixed-size sample ring shared with a real-time audio thread: no allocation and a very short
/// critical section under an unfair lock on that thread.
public final class SampleRing: @unchecked Sendable {
    private let lock = UnfairLock()
    private let buf: UnsafeMutablePointer<Float>
    private let cap: Int
    private var r = 0, w = 0, count = 0

    public init(capacity: Int) {
        cap = capacity
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
    }
    deinit { buf.deallocate() }

    public var available: Int { lock.lock(); defer { lock.unlock() }; return count }

    /// Overwrites the oldest samples when full.
    public func write(_ src: UnsafePointer<Float>, _ n: Int, stride: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<n {
            buf[w] = src[i * stride]
            w = (w + 1) % cap
            if count == cap { r = (r + 1) % cap } else { count += 1 }
        }
    }

    @discardableResult
    public func read(into dst: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let k = min(n, count)
        for i in 0..<k { dst[i] = buf[r]; r = (r + 1) % cap }
        count -= k
        return k
    }

    public func skip(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        let k = min(n, count); r = (r + k) % cap; count -= k
    }

    /// Bends the newest queued samples toward `src` (`n` samples; fewer when less is queued): the last of them becomes
    /// `src`'s last, the first stays nearly as it was. The queue then ends as `src` ends, so audio that followed `src`
    /// joins on without a jump (a splice without a click).
    public func blendTail(_ src: UnsafePointer<Float>, _ n: Int) {
        lock.lock(); defer { lock.unlock() }
        let k = min(n, count)
        guard k > 0 else { return }
        for i in 0..<k {
            let g = Float(i + 1) / Float(k)
            let p = (w - k + i + cap) % cap
            buf[p] = buf[p] * (1 - g) + src[n - k + i] * g
        }
    }

    public func clear() { lock.lock(); r = 0; w = 0; count = 0; lock.unlock() }
}

/// Playout buffer for decoded far-end audio.
/// - A short shortfall is concealed instead of dropping to silence and re-buffering: the last pitch period of the voice
///   is repeated, held 10 ms and then faded out by 60 ms, and the audio that comes back is cross-faded in (2026-12-09:
///   the last 10 ms looped before, a 100 Hz buzz in every gap, heard as a noisy, choppy call on the owner's iPhone).
///   Only ~100 ms without audio un-primes it.
/// - `target` is what must be queued when a frame comes in on time, so a frame as late as the arrival spread still
///   finds 10 ms queued. Until 2026-12-09 it was the level just after the frame went in, 20 ms (a frame) less: the
///   owner's calls played 20-30 ms under their target and concealed 0.5-3.8 % of every call without losing a frame.
/// - The level is steered in quiet frames (inaudible): above `target` a quiet frame is written short (clock drift,
///   bursts, the delay a gap left behind); below it, while the far clock runs measurably slow, a quiet frame is written
///   longer. Speech is never cut or stretched: after a stall (with Bluetooth tethering on, up to ~0.9 s, its frames then
///   arriving in one burst) the backlog plays late and its delay goes in the following pauses; only a backlog over
///   `maxBacklogSeconds` loses its oldest audio (2026-11-25; before, anything 120 ms over the target was cut, words
///   included: 0.7 s of speech in the 2-minute tethering trace).
/// - `target` follows the spread of frame arrival times over the last ~10 s (up at once, down slowly), grows by 5 ms
///   with every concealed gap (more after a real underrun) and shrinks after ~3 s clean, never below that spread.
///   The spread is measured around the far clock's own rate (a drift line), so drift does not widen it; a stall's
///   burst is left out of it (no buffer covers a stall, and it held the target at its maximum for ~10 s).
public final class PlayoutBuffer: @unchecked Sendable {
    private let ring: SampleRing
    private let lock = UnfairLock()
    public private(set) var target: Int
    public let minTarget: Int, maxTarget: Int
    /// The most audio kept queued (samples, `maxBacklogSeconds`).
    public let maxBacklog: Int
    private let rate: Int
    private var primed = false
    public private(set) var underruns = 0
    public private(set) var trimmed = 0
    /// Of `trimmed`, samples that were not quiet frames (a backlog over `maxBacklogSeconds` cut from its oldest end).
    public private(set) var speechTrimmed = 0
    public private(set) var concealedSamples = 0
    /// Samples added by writing quiet frames longer (the level was below target).
    public private(set) var inserted = 0
    private var cleanPulls = 0
    // Actual playout delay: the level at every pull once primed (render thread).
    private var levelSum = 0.0, levelPulls = 0
    /// Mean samples queued when the render thread took audio: the playout delay the listener had (beyond the output's own).
    public var meanBuffered: Double { lock.lock(); defer { lock.unlock() }; return levelPulls > 0 ? levelSum / Double(levelPulls) : 0 }
    /// The far clock against ours from the arrival line (parts per million; > 0: frames come faster than real time).
    public private(set) var driftPpm = 0.0
    /// Mean square of the quietest recent frames: what "quiet" is measured against (audio queue).
    private var noiseFloor: Float = 1e-6
    // Concealment state, render thread only: the newest 40 ms played (`hist`), and the pitch period repeated in a gap.
    private let hist: UnsafeMutablePointer<Float>
    private let histLen: Int
    private let loop: UnsafeMutablePointer<Float>
    private var period = 0, phase = 0
    private var concealRun = 0
    /// After an underrun the audio starts again from silence: faded in.
    private var fadeIn = false

    /// Which late frames the buffer covers: this percentile of the arrival delays in the ~10 s window.
    public let hiPercentile: Double

    public init(rate: Double, hiPercentile: Double = 0.998) {
        self.rate = Int(rate)
        self.hiPercentile = hiPercentile
        minTarget = Int(rate * 0.03)   // 30 ms
        maxTarget = Int(rate * 0.25)   // 250 ms
        target = Int(rate * 0.04)      // start at 40 ms
        jitterFloor = Int(rate * 0.03)
        delays = [Double](repeating: 0, count: 500)
        times = [Double](repeating: 0, count: 500)
        maxBacklog = Int(rate * Self.maxBacklogSeconds)
        ring = SampleRing(capacity: Int(rate * (Self.maxBacklogSeconds + 0.25)))   // the ceiling plus a frame never overwrites
        histLen = Int(rate * 0.04)     // 40 ms: the longest pitch period searched (15 ms) plus a 10 ms window, and room
        hist = .allocate(capacity: histLen)
        hist.initialize(repeating: 0, count: histLen)
        loop = .allocate(capacity: histLen)
        loop.initialize(repeating: 0, count: histLen)
    }
    deinit { hist.deallocate(); loop.deallocate() }

    // Arrival statistics (audio queue only): each frame's delay against an ideal 20 ms clock, last ~10 s.
    private var delays: [Double]
    private var times: [Double]
    private var delayCount = 0, delayNext = 0, sinceStats = 0
    private var firstArrival: UInt64 = 0
    private var startupArrivals = 100
    private var expectedSamples = 0
    /// Stall detection (audio queue): the last frame's time and delay in the window, and the delay before a stall
    /// while its burst is still arriving.
    private var lastNoted = 0.0, lastDelay = 0.0
    private var stallBase: Double?
    /// The previous frame's arrival (uptime ns), and whether the frames after a restart still come as one burst.
    private var lastArrivalAt: UInt64 = 0
    private var inRestartBurst = false
    /// Arrival statistics started again after a gap of seconds (or a reset).
    public private(set) var arrivalRestarts = 0

    /// Forgets the arrival window and the drift estimate; the next frames are measured as at a call's start (a shorter
    /// settling time: the link is already tuned for the call).
    private func restartArrivals() {
        firstArrival = 0; expectedSamples = 0; delayCount = 0; delayNext = 0; sinceStats = 0
        lastNoted = 0; lastDelay = 0; stallBase = nil
        driftPpm = 0
        startupArrivals = Self.restartSettleFrames
        inRestartBurst = true
        arrivalRestarts += 1
    }
    /// The target the arrival statistics ask for (samples); `target` never shrinks below it and jumps up to it.
    /// Written on the audio queue, read for statistics.
    public private(set) var jitterFloor: Int
    /// Lost frames filled in by the decoder's concealment (pushed with `concealed`).
    public private(set) var concealedFrames = 0

    /// Audio queue (not real-time): converts outside any lock the render thread uses. `at`: when the frame arrived
    /// (uptime ns); `missing`: frames lost just before this one (they never come, so they do not count as late).
    /// `concealed`: decoder concealment standing in for a lost frame (fills its place, is no arrival).
    public func push(_ pcm: [Int16], at: UInt64 = DispatchTime.now().uptimeNanoseconds, missing: Int = 0, concealed: Bool = false) {
        if concealed { expectedSamples += pcm.count; concealedFrames += 1 } else { noteArrival(samples: pcm.count, missing: missing, at: at) }
        let f = pcm.map { Float($0) / 32768 }
        let energy = f.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, f.count))
        noiseFloor = energy < noiseFloor ? max(energy, 1e-10) : noiseFloor * 1.01   // falls at once, rises ~2 dB/s
        let quiet = energy < 1e-3 && (energy < 1e-5 || energy < noiseFloor * 6)
        lock.lock()
        let tgt = target, isPrimed = primed
        lock.unlock()
        // Steering in quiet frames only (never queued speech), against `target` queued before the frame plus the frame:
        // above that + 10 ms the frame is written short. Below it - 10 ms, while the far clock runs measurably slow, it is
        // written longer by repeating its end (else the buffer would run dry every few seconds; without drift a gap
        // refills it by itself, and filling up to a target that one freak stall raised would only add delay). Each splice
        // bends the queue's end toward what followed in the frame, so the next audio joins on without a click.
        var n = f.count
        let before = ring.available
        var add = 0
        let want = tgt + f.count
        let splice = min(f.count, rate / 500)   // 2 ms
        if quiet && before + n > want + minTarget / 3 { n -= min(before + n - want, n) }
        else if quiet && isPrimed && driftPpm < -Self.slowClockPpm && before + n + minTarget / 3 < want { add = max(0, min(want - before - n, f.count - splice)) }
        f.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            if n > 0 { ring.write(base, n) }
            // The frame's end left out (or all of it): the queue ends as the frame ended.
            if n < f.count { ring.blendTail(base + f.count - splice, splice) }
            if add > 0 {
                // Its last `add` samples again: the queue's end first bent toward what came before them.
                ring.blendTail(base + f.count - add - splice, splice)
                ring.write(base + f.count - add, add)
            }
        }
        var live = before + n + add
        var skip = f.count - n
        // A backlog beyond the ceiling (a stall of most of a second, then its frames in one burst) loses its oldest
        // audio. Below it nothing is cut from speech: the listener already waited through the stall, and every word
        // still comes, a little late; the delay goes again in the next pauses (quiet frames written short, above).
        var cut = 0
        let ceiling = max(tgt + maxTarget, maxBacklog)
        if live > ceiling { cut = live - ceiling; ring.skip(cut); skip += cut; live = ceiling }
        lock.lock()
        if !primed && live >= tgt { primed = true }
        trimmed += skip
        speechTrimmed += cut
        inserted += add
        lock.unlock()
    }

    /// Real-time thread: fills `out`, returns how many samples were real audio.
    @discardableResult
    public func pull(into out: UnsafeMutablePointer<Float>, count: Int) -> Int {
        lock.lock()
        let isPrimed = primed, tgt = target
        lock.unlock()
        guard isPrimed else { for i in 0..<count { out[i] = 0 }; return 0 }
        let level = ring.available
        // After a gap keep concealing until half the target is back: frames lost (not late) would otherwise leave
        // the buffer running on empty, and every small jitter spike would be another gap.
        let n = concealRun > 0 && ring.available < tgt / 2 ? 0 : ring.read(into: out, count)
        if n == count {
            if concealRun > 0 {
                // Back from concealment: cross-fade from the repeated period into the audio over 5 ms (no click, no dip).
                let fade = min(n, rate / 200)
                for i in 0..<fade {
                    let g = Float(i + 1) / Float(fade + 1)
                    out[i] = out[i] * g + nextConcealed() * (1 - g)
                }
            } else if fadeIn {
                let fade = min(n, rate / 200)
                for i in 0..<fade { out[i] *= Float(i + 1) / Float(fade + 1) }
            }
            concealRun = 0
            fadeIn = false
            remember(out, count)
            lock.lock()
            levelSum += Double(level); levelPulls += 1
            cleanPulls += 1
            // ~3 s clean: shrink, but not below what the arrival statistics ask for.
            if cleanPulls > 300 && target > max(minTarget, jitterFloor) { target = max(jitterFloor, target - minTarget / 6); cleanPulls = 0 }
            lock.unlock()
            return n
        }
        // Shortfall: repeat the voice's last pitch period (held 10 ms, faded out by 60 ms) instead of a hard gap.
        // A new gap also deepens the buffer a little: frames over Bluetooth arrive in bursts (gaps of 60-77 ms
        // against a 40 ms target were concealed every few seconds on a real iPhone, 2026-11-22), and only a full
        // 100 ms dropout used to grow the target. It shrinks again after ~3 s without a gap.
        if concealRun == 0 {
            if n > 0 { remember(out, n) }
            startConcealment()
            lock.lock()
            target = min(maxTarget, target + rate / 200)
            lock.unlock()
        }
        for i in n..<count { out[i] = nextConcealed() }
        lock.lock()
        levelSum += Double(level); levelPulls += 1
        concealedSamples += count - n
        cleanPulls = 0
        if concealRun > rate / 10 {
            // ~100 ms with nothing: really out of audio. Re-buffer a little deeper.
            primed = false
            underruns += 1
            target = min(maxTarget, target + minTarget / 3)
            concealRun = 0
            fadeIn = true
        }
        lock.unlock()
        return n
    }

    /// The pitch period of the newest audio played (5-15 ms, the lag that best repeats its last 10 ms) and the loop
    /// repeated in the gap: that period, its end cross-faded (a quarter period) into what came before its start, so each
    /// repeat joins the next without a jump. Render thread; ~26 000 multiply-adds at 16 kHz, once per gap.
    private func startConcealment() {
        let minP = max(1, rate / 200), maxP = min(rate * 15 / 1000, histLen / 2)
        let win = min(rate / 100, histLen - maxP)
        var best = minP, bestScore = -Float.greatestFiniteMagnitude
        for p in minP...maxP {
            var xy: Float = 0, yy: Float = 0
            for i in (histLen - win)..<histLen { let y = hist[i - p]; xy += hist[i] * y; yy += y * y }
            let score = yy > 0 ? xy / yy.squareRoot() : 0
            if score > bestScore { bestScore = score; best = p }
        }
        period = best
        for i in 0..<period { loop[i] = hist[histLen - period + i] }
        let q = period / 4
        for i in 0..<q {
            let g = Float(i + 1) / Float(q + 1)
            loop[period - q + i] = hist[histLen - q + i] * (1 - g) + hist[histLen - period - q + i] * g
        }
        phase = 0
    }

    /// The next concealed sample: the loop, at full level for 10 ms, then fading to nothing by 60 ms.
    private func nextConcealed() -> Float {
        let hold = rate / 100, fade = rate / 20
        let g: Float = concealRun < hold ? 1 : max(0, 1 - Float(concealRun - hold) / Float(fade))
        let x = period > 0 ? loop[phase] * g : 0
        if period > 0 { phase = (phase + 1) % period }
        concealRun += 1
        return x
    }

    /**
     * The delay of each frame against an ideal clock started by the first one; the spread of the last ~10 s is how much
     * the buffer must hold so the late frames are still in time. The spread is taken around a drift line through the
     * delays (the far clock's rate against ours: a drift of 2 % would otherwise add 200 ms in 10 s), from
     * the 2nd percentile to the [hiPercentile] (one freak spike does not count; the late frames over Bluetooth are a
     * few periodic hold-ups of 60-77 ms, and the buffer should cover most of them). Recomputed every 0.5 s; the target
     * follows it up at once (before the next gap is concealed, not after) and down only by the clean-playout shrink.
     */
    private func noteArrival(samples: Int, missing: Int, at: UInt64) {
        // No frame for seconds (the link dropped and came back, a new session, the phone moved the call's audio): what
        // comes next is a new stream as far as timing goes. The old window would put a step of seconds between its
        // halves (a drift of hundreds of thousands of ppm) or leave every later frame out as a stall's burst, so the
        // arrival statistics start again, like at the call's start (the target and the audio queued stay).
        let sinceLast = lastArrivalAt > 0 && at > lastArrivalAt ? Double(at - lastArrivalAt) / 1e6 : 0
        lastArrivalAt = at
        if sinceLast > Self.restartGapMs { restartArrivals(); return }
        // After a restart, the burst a relink may deliver first (frames queued on the way, all within a few ms) is no
        // measure of the link either.
        if inRestartBurst { if sinceLast < Self.burstSpacingMs { return }; inRestartBurst = false }
        // The first ~2 s are no measure of the link: the connection interval is still being shortened for the call
        // (a 250-280 ms hold-up then, on a real iPhone, 2026-11-23), which kept the target at its maximum for
        // the next 10 s. Concealed gaps deepen the buffer meanwhile.
        if startupArrivals > 0 { startupArrivals -= 1; return }
        if firstArrival == 0 || at < firstArrival { firstArrival = at; expectedSamples = 0; delayCount = 0; delayNext = 0; lastNoted = 0; stallBase = nil }
        expectedSamples += missing * samples
        let t = Double(at - firstArrival) / 1e6
        let d = t - Double(expectedSamples) * 1000 / Double(rate)
        expectedSamples += samples
        // A stall far longer than any buffer could cover (no frame for over `stallMs`, then its frames in one burst)
        // says nothing about the link's usual spread: its late frames are left out of the window, or one stall held
        // the target at its maximum, and with the stall's backlog kept (not cut) that maximum was the delay for ~10 s.
        if lastNoted > 0 && t - lastNoted > Self.stallMs { stallBase = lastDelay }
        lastNoted = t
        if let base = stallBase {
            // The burst: every frame later than the spread already covers (it ends with the first one in time).
            if d > base + Double(jitterFloor) * 1000 / Double(rate) { return }
            stallBase = nil
        }
        lastDelay = d
        delays[delayNext] = d
        times[delayNext] = t
        delayNext = (delayNext + 1) % delays.count
        delayCount = min(delayCount + 1, delays.count)
        sinceStats += 1
        guard sinceStats >= 25, delayCount >= 50 else { return }
        sinceStats = 0
        let (spread, slope) = Self.spread(times: times, delays: delays, count: delayCount, hi: hiPercentile)
        driftPpm = -slope * 1e6
        let floor = min(maxTarget, max(minTarget, Int((spread + Self.marginMs) * Double(rate) / 1000)))
        lock.lock()
        jitterFloor = floor
        if target < floor { target = floor }
        lock.unlock()
    }

    /// Percentile spread of `delays` around their drift line against `times` (ms), and the line's slope. The slope comes
    /// from the early frames (10th percentile) of each half of the window: late frames and stalls do not tilt it.
    static func spread(times: [Double], delays: [Double], count n: Int, lo: Double = 0.02, hi: Double) -> (Double, Double) {
        let slope = driftSlope(times: times, delays: delays, count: n)
        var r = [Double](repeating: 0, count: n)
        for i in 0..<n { r[i] = delays[i] - slope * times[i] }
        r.sort()
        return (r[min(n - 1, Int(Double(n - 1) * hi))] - r[Int(Double(n - 1) * lo)], slope)
    }

    /// ms of delay per ms of time; 0 for a window shorter than ~4 s (too short to tell drift from jitter).
    static func driftSlope(times: [Double], delays: [Double], count n: Int) -> Double {
        let idx = (0..<n).sorted { times[$0] < times[$1] }
        guard n >= 100, let t0 = idx.first.map({ times[$0] }), let t1 = idx.last.map({ times[$0] }), t1 - t0 > 4000 else { return 0 }
        func early(_ part: ArraySlice<Int>) -> (Double, Double) {
            let d = part.map { delays[$0] }.sorted()
            let t = part.map { times[$0] }.reduce(0, +) / Double(part.count)
            return (t, d[d.count / 10])
        }
        let a = early(idx[0..<n / 2]), b = early(idx[n / 2..<n])
        return b.0 > a.0 ? (b.1 - a.1) / (b.0 - a.0) : 0
    }

    /// The arrival window's residual delays (ms, around the drift line) at a few percentiles, for traces. Audio queue only.
    public func arrivalSummary() -> String {
        guard delayCount >= 50 else { return "arrivals: \(delayCount)" }
        let n = delayCount
        let slope = Self.driftSlope(times: times, delays: delays, count: n)
        let r = (0..<n).map { delays[$0] - slope * times[$0] }.sorted()
        func p(_ q: Double) -> Double { r[min(n - 1, Int(Double(n - 1) * q))] - r[Int(Double(n - 1) * 0.02)] }
        return String(format: "spread p50 %.0f p90 %.0f p99 %.0f p99.8 %.0f max %.0f ms (n %d, drift %.0f ppm)", p(0.5), p(0.9), p(0.99), p(0.998), p(1), n, -slope * 1e6)
    }

    /// A far clock slower than this (ppm) is made up for in quiet frames. Real clocks are tens of ppm apart; the
    /// estimate from a 10 s window with hold-ups wanders by up to ~800 ppm.
    static let slowClockPpm = 3000.0

    /// No frame for this long (ms) is a stall, not jitter (the arrival statistics leave its burst out).
    static let stallMs = 250.0

    /// No frame for this long (ms) restarts the arrival statistics: a relink or a new session, not a stall (stalls with
    /// Bluetooth tethering on last up to ~0.9 s and keep their frames).
    public static let restartGapMs = 2000.0
    /// Frames closer together than this (ms) right after a restart are its burst and not measured.
    static let burstSpacingMs = 8.0
    /// Frames not measured after a restart (1 s), like the first ~2 s of a call.
    static let restartSettleFrames = 50

    /// The most audio kept queued (s): beyond it the oldest is cut, speech or not.
    public static let maxBacklogSeconds = 0.8

    /// Room beyond the arrival spread: the render thread takes 10 ms at a time.
    static let marginMs = 10.0

    private func remember(_ out: UnsafeMutablePointer<Float>, _ count: Int) {
        let k = min(count, histLen)
        // Keep the newest 40 ms, in order, so concealment continues the waveform. A pull shorter than that shifts the
        // kept samples down first: source and destination overlap there, so it is a memmove (an explicit one: the
        // copy direction matters and must not depend on how a pointer helper is implemented).
        if k == histLen { hist.update(from: out + (count - k), count: k) }
        else {
            memmove(hist, hist + k, (histLen - k) * MemoryLayout<Float>.stride)
            (hist + (histLen - k)).update(from: out + (count - k), count: k)
        }
    }

    /** Samples queued right now (the playout delay beyond the output's own). */
    public var buffered: Int { ring.available }

    /// Drops the queued audio and starts the arrival statistics again (audio queue; e.g. after an interruption).
    public func reset() { ring.clear(); lock.lock(); primed = false; concealRun = 0; fadeIn = true; lock.unlock(); restartArrivals() }
}
