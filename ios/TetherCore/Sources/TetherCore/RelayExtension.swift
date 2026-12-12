import Foundation

/// The iPhone client for Bark setup and test pushes (Android `RelayExtension`, protocol §7).
public final class RelayExtension: TetherExtension {
    public struct BarkRequest: Codable, Equatable, Sendable {
        public let device: String
        public let key: String
        public init(device: String, key: String) { self.device = device; self.key = key }
    }

    public struct BarkReply: Codable, Equatable, Sendable {
        public let ok: Bool
        public let error: String?
        public init(ok: Bool, error: String? = nil) { self.ok = ok; self.error = error }
    }

    public struct TestPushReply: Codable, Equatable, Sendable {
        public let sent: Bool
        public let status: Int
        public let error: String?
        public init(sent: Bool, status: Int, error: String? = nil) {
            self.sent = sent; self.status = status; self.error = error
        }
    }

    public struct BarkResult: Equatable, Sendable {
        public let ok: Bool
        public let error: String?
        public init(ok: Bool, error: String? = nil) { self.ok = ok; self.error = error }
    }

    public struct TestPushResult: Equatable, Sendable {
        public let sent: Bool
        public let status: Int
        public let error: String?
        public init(sent: Bool, status: Int, error: String? = nil) {
            self.sent = sent; self.status = status; self.error = error
        }
    }

    public static let barkType = Ext.relay + ".bark"
    public static let testType = Ext.relay + ".test"
    public let id = Ext.relay
    public var types: Set<String> { [Self.barkType, Self.testType] }
    public var onBarkResult: ((BarkResult) -> Void)?
    public var onTestPushResult: ((TestPushResult) -> Void)?

    private enum Request { case bark, test }
    private var pending: [Int: Request] = [:]
    private var timeoutItems: [Int: DispatchWorkItem] = [:]
    private let timeoutSeconds: TimeInterval

    public static let defaultTimeoutSeconds: TimeInterval = 15

    public init() { timeoutSeconds = Self.defaultTimeoutSeconds }

    init(timeoutSeconds: TimeInterval) { self.timeoutSeconds = timeoutSeconds }

    /// Send Bark's device key and AES key to the Android phone; the reply arrives through `onBarkResult`.
    @discardableResult
    public func sendBarkConfiguration(_ session: ExtensionSession, device: String, key: String) -> Int? {
        let id = session.request(Self.barkType, BarkRequest(device: device, key: key))
        if let id {
            pending[id] = .bark
            scheduleTimeout(for: id)
        }
        return id
    }

    /// Ask the Android phone to send a forced test push; the reply arrives through `onTestPushResult`.
    @discardableResult
    public func sendTestPush(_ session: ExtensionSession) -> Int? {
        let id = session.request(Self.testType, Empty())
        if let id {
            pending[id] = .test
            scheduleTimeout(for: id)
        }
        return id
    }

    public func linkChanged(_ session: ExtensionSession, up: Bool) {
        guard !up else { return }
        let requests = Array(pending)
        pending.removeAll()
        for (id, request) in requests {
            timeoutItems.removeValue(forKey: id)?.cancel()
            fail(request, error: "link_disconnected")
        }
    }

    public func received(_ message: ExtensionMessage, on session: ExtensionSession) throws {
        guard let re = message.re, let request = pending.removeValue(forKey: re) else { return }
        timeoutItems.removeValue(forKey: re)?.cancel()
        do {
            if message.t == MsgType.error {
                let error = try message.body(ErrorBody.self)
                fail(request, error: error.code ?? error.msg)
                return
            }

            switch request {
            case .bark:
                guard message.t == Self.barkType else { throw ExtensionError.invalid("unexpected Bark reply type") }
                let reply = try message.body(BarkReply.self)
                onBarkResult?(BarkResult(ok: reply.ok, error: reply.error))
            case .test:
                guard message.t == Self.testType else { throw ExtensionError.invalid("unexpected test-push reply type") }
                let reply = try message.body(TestPushReply.self)
                onTestPushResult?(TestPushResult(sent: reply.sent, status: reply.status, error: reply.error))
            }
        } catch {
            fail(request, error: "bad_reply")
            throw error
        }
    }

    private func scheduleTimeout(for id: Int) {
        let item = DispatchWorkItem { [weak self] in self?.timedOut(id) }
        timeoutItems[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
    }

    private func timedOut(_ id: Int) {
        guard let request = pending.removeValue(forKey: id) else { return }
        timeoutItems[id] = nil
        fail(request, error: "no_reply")
    }

    /// A Bark dashboard URL can be pasted as-is; only its first path component is the device key.
    public static func deviceKey(from input: String) -> String? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URLComponents(string: input),
           url.scheme?.lowercased() == "https", url.host?.lowercased() == "api.day.app",
           url.user == nil, url.password == nil, url.port == nil,
           let component = url.path.split(separator: "/", omittingEmptySubsequences: true).first {
            let key = String(component)
            return isValidDeviceKey(key) ? key : nil
        }
        return isValidDeviceKey(input) ? input : nil
    }

    public static func isValidDeviceKey(_ key: String) -> Bool {
        let bytes = key.utf8
        return (1...64).contains(bytes.count) && bytes.allSatisfy {
            isAlphaNumeric($0) || $0 == 45 || $0 == 95
        }
    }

    public static func isValidEncryptionKey(_ key: String) -> Bool {
        let bytes = key.utf8
        return bytes.count == 32 && bytes.allSatisfy(isAlphaNumeric)
    }

    private func fail(_ request: Request, error: String) {
        switch request {
        case .bark: onBarkResult?(BarkResult(ok: false, error: error))
        case .test: onTestPushResult?(TestPushResult(sent: false, status: 0, error: error))
        }
    }

    private static func isAlphaNumeric(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
    }
}
