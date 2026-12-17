import Foundation

/// Severity values accepted by the diagnostics relay.
@_spi(TetherApp) public enum ProblemSeverity: String, Codable, Sendable {
    case error
    case warn
}

/// One scrubbed, aggregated problem occurrence.
@_spi(TetherApp) public struct ProblemEntry: Codable, Equatable, Sendable {
    public var t: Int64
    public var first: Int64
    public var sev: ProblemSeverity
    public var code: String
    public var msg: String
    public var n: Int

    public init(t: Int64, first: Int64, sev: ProblemSeverity, code: String, msg: String, n: Int) {
        self.t = t
        self.first = first
        self.sev = sev
        self.code = code
        self.msg = msg
        self.n = n
    }
}

/// A frozen body and revision snapshot. Pass the same value to `markUploaded` only after a 204 response.
@_spi(TetherApp) public struct ProblemLogUpload: Sendable {
    public let body: Data
    public let entries: [ProblemEntry]
    fileprivate let revisions: [UUID: UInt64]

    fileprivate init(body: Data, entries: [ProblemEntry], revisions: [UUID: UInt64]) {
        self.body = body
        self.entries = entries
        self.revisions = revisions
    }
}

/// Persistent, privacy-scrubbed problem history and upload bookkeeping.
@_spi(TetherApp) public final class ProblemLog: @unchecked Sendable {
    public static let shared = ProblemLog()
    public static let maxEntries = 500
    public static let maxMessageLength = 200
    public static let maxUploadEntries = 200
    public static let maxUploadBytes = 32 * 1024
    public static let retentionMilliseconds: Int64 = 30 * 24 * 60 * 60 * 1_000
    public static let uploadIntervalMilliseconds: Int64 = 24 * 60 * 60 * 1_000

    private struct StoredEntry: Codable {
        var id: UUID
        var entry: ProblemEntry
        var revision: UInt64
        var pending: Bool
    }

    private struct PersistedState: Codable {
        var entries: [StoredEntry] = []
        var lastSuccessfulUploadAt: Int64?
    }

    private static let numberRun = try! NSRegularExpression(
        pattern: #"(?<!\p{Nd})\+?\p{Nd}(?:[\p{Nd} +\-]*\p{Nd})?(?!\p{Nd})"#)

    private let lock = NSLock()
    private let url: URL
    private let clock: () -> Date
    private var state: PersistedState

    public init(url: URL? = nil, clock: @escaping () -> Date = Date.init) {
        self.url = url ?? Self.applicationSupportURL()
        self.clock = clock
        if let data = try? Data(contentsOf: self.url),
           let saved = try? JSONDecoder().decode(PersistedState.self, from: data) {
            state = saved
        } else {
            state = PersistedState()
        }
        let count = state.entries.count
        pruneAndCap(at: Self.milliseconds(clock()))
        if count != state.entries.count { persist() }
    }

    /// Records a scrubbed occurrence, folding repeats of the same code and message into the last hour.
    @discardableResult
    public func record(_ severity: ProblemSeverity, code: String, message: String) -> ProblemEntry {
        lock.lock()
        defer { lock.unlock() }

        let now = Self.milliseconds(clock())
        pruneAndCap(at: now)
        let cleanMessage = Self.scrub(message)
        let cleanCode = String(code.prefix(80))
        let oldestDedupeTime = now - 60 * 60 * 1_000

        if let index = state.entries.indices.reversed().first(where: {
            let entry = state.entries[$0].entry
            return entry.code == cleanCode && entry.msg == cleanMessage && entry.first >= oldestDedupeTime && entry.first <= now
        }) {
            var stored = state.entries[index]
            stored.entry.t = now
            stored.entry.n += 1
            stored.entry.sev = severity
            stored.revision &+= 1
            stored.pending = true
            state.entries[index] = stored
            pruneAndCap(at: now)
            persist()
            return stored.entry
        }

        let entry = ProblemEntry(t: now, first: now, sev: severity, code: cleanCode, msg: cleanMessage, n: 1)
        state.entries.append(StoredEntry(id: UUID(), entry: entry, revision: 1, pending: true))
        pruneAndCap(at: now)
        persist()
        return entry
    }

    /// Kept entries, newest first. Expired entries are removed before returning.
    public func entries(limit: Int? = nil) -> [ProblemEntry] {
        lock.lock()
        defer { lock.unlock() }
        let before = state.entries.count
        pruneAndCap(at: Self.milliseconds(clock()))
        if before != state.entries.count { persist() }
        let newestFirst = state.entries.reversed().map(\.entry)
        guard let limit else { return newestFirst }
        return Array(newestFirst.prefix(max(0, limit)))
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let before = state.entries.count
        pruneAndCap(at: Self.milliseconds(clock()))
        if before != state.entries.count { persist() }
        return state.entries.reduce(into: 0) { if $1.pending { $0 += 1 } }
    }

    /// True before the first successful upload and once 24 hours have elapsed after the last one.
    public var isUploadDue: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let last = state.lastSuccessfulUploadAt else { return true }
        let now = Self.milliseconds(clock())
        return now >= last && now - last >= Self.uploadIntervalMilliseconds
    }

    /// Builds the bounded payload, including an empty heartbeat when there are no changed entries.
    public func prepareUpload(app: String, sent: Int64? = nil) -> ProblemLogUpload {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.milliseconds(clock())
        let before = state.entries.count
        pruneAndCap(at: now)
        if before != state.entries.count { persist() }

        let encoder = JSONEncoder()
        let appData = (try? encoder.encode(String(app.prefix(256)))) ?? Data("\"\"".utf8)
        let stamp = sent ?? now
        let prefix = Data("{\"app\":".utf8) + appData + Data(",\"sent\":\(stamp),\"entries\":[".utf8)
        let suffix = Data("]}".utf8)
        var selected: [StoredEntry] = []
        var encodedEntries: [Data] = []
        var byteCount = prefix.count + suffix.count

        for item in state.entries where item.pending {
            guard selected.count < Self.maxUploadEntries,
                  let encoded = try? encoder.encode(item.entry) else { break }
            let separator = selected.isEmpty ? 0 : 1
            guard byteCount + separator + encoded.count <= Self.maxUploadBytes else { continue }
            selected.append(item)
            encodedEntries.append(encoded)
            byteCount += separator + encoded.count
        }

        var body = Data()
        body.reserveCapacity(byteCount)
        body.append(prefix)
        for (index, encoded) in encodedEntries.enumerated() {
            if index > 0 { body.append(0x2c) }
            body.append(encoded)
        }
        body.append(suffix)
        let revisions = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0.revision) })
        return ProblemLogUpload(body: body, entries: selected.map(\.entry), revisions: revisions)
    }

    /// Call only after the relay returns 204. Entries changed after the body was prepared remain pending.
    public func markUploaded(_ upload: ProblemLogUpload) {
        lock.lock()
        defer { lock.unlock() }
        for index in state.entries.indices {
            let item = state.entries[index]
            if upload.revisions[item.id] == item.revision { state.entries[index].pending = false }
        }
        state.lastSuccessfulUploadAt = Self.milliseconds(clock())
        persist()
    }

    private func pruneAndCap(at now: Int64) {
        let cutoff = now - Self.retentionMilliseconds
        state.entries.removeAll { $0.entry.t < cutoff }
        state.entries.sort {
            if $0.entry.t != $1.entry.t { return $0.entry.t < $1.entry.t }
            return $0.entry.first < $1.entry.first
        }
        if state.entries.count > Self.maxEntries {
            state.entries.removeFirst(state.entries.count - Self.maxEntries)
        }
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private static func applicationSupportURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("problems.json")
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    private static func scrub(_ message: String) -> String {
        let ns = message as NSString
        let matches = numberRun.matches(in: message, range: NSRange(location: 0, length: ns.length))
        var clean = message
        for match in matches.reversed() {
            let run = ns.substring(with: match.range)
            let digits = run.unicodeScalars.reduce(into: 0) { if CharacterSet.decimalDigits.contains($1) { $0 += 1 } }
            if digits >= 5, let range = Range(match.range, in: clean) { clean.replaceSubrange(range, with: "#") }
        }
        return String(clean.prefix(Self.maxMessageLength))
    }
}
