import Foundation

enum RelayFrames {
    enum Parsed: Equatable {
        case peer(up: Bool)
        case pong
        case ignored
    }

    private struct Envelope: Decodable {
        var t: String?
        var up: Bool?
    }

    static let foregroundFrame = #"{"t":"fg"}"#

    static func parse(_ text: String) -> Parsed {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONDecoder().decode(Envelope.self, from: data),
              let type = frame.t else { return .ignored }
        switch type {
        case "peer":
            guard let up = frame.up else { return .ignored }
            return .peer(up: up)
        case "pong":
            return .pong
        default:
            return .ignored
        }
    }

    static func backoffSeconds(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 1 }
        guard attempt < 5 else { return 30 }
        return TimeInterval(1 << attempt)
    }

    static func rejectRetryDelay(forReason reason: Int) -> TimeInterval? {
        switch reason {
        case 2: return 60
        case 4: return 5
        default: return nil
        }
    }
}
