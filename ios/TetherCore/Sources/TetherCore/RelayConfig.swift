import Foundation

/// Relay connection information encoded in the optional `r` pairing-link parameter.
public struct RelayConfig: Equatable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public var baseURL: String
    public var room: String
    public var clientSecret: String

    /// Self-hosted test relay on an Iranian VM, reached by IP with its certificate pinned.
    public static let testRelayBaseURL = "https://203.0.113.10#sha256=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    /// The same room and secret on another relay.
    public func through(baseURL: String) -> RelayConfig {
        RelayConfig(baseURL: baseURL, room: room, clientSecret: clientSecret)
    }

    /// Request endpoint without a pin fragment or trailing path separator.
    public var endpointURL: String {
        var endpoint = String(baseURL.prefix(while: { $0 != "#" }))
        while endpoint.last == "/" { endpoint.removeLast() }
        return endpoint
    }

    /// The validated SHA-256 leaf-certificate pin carried in the base URL fragment.
    public var certPin: String? { Self.pin(in: baseURL) }

    public init(baseURL: String, room: String, clientSecret: String) {
        self.baseURL = baseURL
        self.room = room
        self.clientSecret = clientSecret
    }

    public var description: String {
        "RelayConfig(baseURL: \(baseURL), room: \(room), clientSecret: <redacted>)"
    }

    public var debugDescription: String { description }

    /// The relay's client WebSocket endpoint, or nil if `baseURL` has no usable HTTP(S) host.
    public var webSocketURL: URL? {
        guard let base = URLComponents(string: endpointURL),
              let scheme = base.scheme,
              scheme == "http" || scheme == "https",
              let host = base.host, !host.isEmpty else { return nil }

        var socket = URLComponents()
        socket.scheme = scheme == "https" ? "wss" : "ws"
        socket.host = host
        socket.port = base.port
        socket.path = "/v1/rooms/\(room)/ws"
        socket.queryItems = [URLQueryItem(name: "role", value: "client")]
        return socket.url
    }

    /// Parses base64url(UTF-8 "<baseURL>|<room>|<clientSecret>").
    public static func parse(param: String) -> RelayConfig? {
        let encoded = param.utf8
        guard !encoded.isEmpty,
              encoded.count % 4 != 1,
              encoded.allSatisfy(isBase64URLByte),
              let data = Data(base64URL: param),
              let decoded = String(data: data, encoding: .utf8) else { return nil }

        let fields = decoded.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3 else { return nil }
        let baseURL = String(fields[0])
        let room = String(fields[1])
        let clientSecret = String(fields[2])

        guard baseURL.hasPrefix("http://") || baseURL.hasPrefix("https://"),
              isBase64URLToken(room, length: 22),
              isBase64URLToken(clientSecret, length: 43) else { return nil }

        let config = RelayConfig(baseURL: baseURL, room: room, clientSecret: clientSecret)
        guard !baseURL.contains("#") || config.certPin != nil else { return nil }
        return config
    }

    private static func pin(in baseURL: String) -> String? {
        guard let separator = baseURL.firstIndex(of: "#") else { return nil }
        let fragment = baseURL[baseURL.index(after: separator)...]
        guard fragment.hasPrefix("sha256=") else { return nil }
        let pin = fragment.dropFirst("sha256=".count)
        guard pin.utf8.count == 43, pin.utf8.allSatisfy(isBase64URLByte) else { return nil }
        return String(pin)
    }

    private static func isBase64URLToken(_ value: String, length: Int) -> Bool {
        let bytes = value.utf8
        return bytes.count == length && bytes.allSatisfy(isBase64URLByte)
    }

    private static func isBase64URLByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }
}
