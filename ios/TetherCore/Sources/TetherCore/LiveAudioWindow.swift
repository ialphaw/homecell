/// What the listener heard over the last few seconds of a call: frames lost and the longest silence. The call screen's
/// "Weak connection" follows this, so it tracks the call as it is now instead of totals that only exist at the call's end.
public struct LiveAudioWindow: Equatable, Sendable {
    /// How far back the window looks.
    public static let spanMs: Int64 = 3_000

    public struct Snapshot: Equatable, Sendable {
        /// Lost frames over lost + received in the window.
        public let lossFraction: Double
        /// The longest wait between two frames in the window, including the wait since the last one; nil before any frame.
        public let worstGapMs: Double?
    }

    private struct Sample: Equatable, Sendable {
        let atMs: Int64
        let lost: Int
        let gapMs: Double
    }

    private var samples: [Sample] = []
    private var lastFrameMs: Int64?

    public init() {}

    /// A frame arrived at [nowMs]; [lost] frames before it never came.
    public mutating func frame(at nowMs: Int64, lost: Int) {
        let gap = lastFrameMs.map { Double(max(0, nowMs - $0)) } ?? 0
        samples.append(Sample(atMs: nowMs, lost: max(0, lost), gapMs: gap))
        lastFrameMs = nowMs
        prune(at: nowMs)
    }

    /// The window as of [nowMs]. A silence still going on counts as a gap, so an outage shows while it lasts.
    public mutating func snapshot(at nowMs: Int64) -> Snapshot {
        prune(at: nowMs)
        guard let last = lastFrameMs else { return Snapshot(lossFraction: 0, worstGapMs: nil) }
        let lost = samples.reduce(0) { $0 + $1.lost }
        let total = lost + samples.count
        let silence = Double(max(0, nowMs - last))
        let worst = max(samples.map(\.gapMs).max() ?? 0, silence)
        return Snapshot(lossFraction: total > 0 ? Double(lost) / Double(total) : 0, worstGapMs: worst)
    }

    private mutating func prune(at nowMs: Int64) {
        let cutoff = nowMs - Self.spanMs
        if let firstKept = samples.firstIndex(where: { $0.atMs > cutoff }) {
            if firstKept > 0 { samples.removeFirst(firstKept) }
        } else {
            samples.removeAll()
        }
    }
}
