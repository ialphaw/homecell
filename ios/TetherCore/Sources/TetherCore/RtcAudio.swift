#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum RtcPacketType: UInt8, Equatable, Sendable {
    case audio = 1
    case keepalive = 2
}

public enum RtcAudioError: Error, Equatable {
    case malformed
    case authFailed
    case replay
    case exhausted
}

/// Authenticated unordered audio packets, with independent keys and replay state from link records.
public final class RtcAudioCipher: @unchecked Sendable {
    private static let packetLimit: UInt64 = 1 << 32
    private static let replayWindowSize: UInt64 = 256
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let lock = NSLock()
    private var sendCounterValue: UInt64 = 0
    private var rejectedValue = 0
    private var highestReceived: UInt64?
    /// Bit zero is the highest received counter; four words retain the preceding 255 counters.
    private var receivedWindow = [UInt64](repeating: 0, count: 4)

    public init(sendRecordKey: Data, recvRecordKey: Data) {
        sendKey = Self.deriveKey(sendRecordKey)
        recvKey = Self.deriveKey(recvRecordKey)
    }

    /// HKDF-SHA256 key for one record direction.
    static func deriveKey(_ recordKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: recordKey),
                               salt: Data("tether-rtc".utf8), info: Data("audio v1".utf8),
                               outputByteCount: 32)
    }

    public var sendCounter: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return sendCounterValue
    }

    public var rejected: Int {
        lock.lock(); defer { lock.unlock() }
        return rejectedValue
    }

    public func seal(_ type: RtcPacketType, _ plaintext: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard sendCounterValue < Self.packetLimit else { throw RtcAudioError.exhausted }

        let counter = sendCounterValue
        let counterBytes = Self.counterBytes(counter)
        let aad = Data([type.rawValue]) + counterBytes
        let box = try AES.GCM.seal(plaintext, using: sendKey,
                                   nonce: AES.GCM.Nonce(data: Self.nonce(counterBytes)),
                                   authenticating: aad)
        var packet = Data([type.rawValue])
        packet.append(counterBytes)
        packet.append(contentsOf: box.ciphertext)
        packet.append(contentsOf: box.tag)
        sendCounterValue += 1
        return packet
    }

    public func open(_ packet: Data) throws -> (RtcPacketType, Data) {
        lock.lock(); defer { lock.unlock() }
        guard packet.count >= 25,
              let type = RtcPacketType(rawValue: packet[packet.startIndex]) else {
            rejectedValue += 1
            throw RtcAudioError.malformed
        }

        let counterStart = packet.index(packet.startIndex, offsetBy: 1)
        let ciphertextStart = packet.index(packet.startIndex, offsetBy: 9)
        let counterBytes = packet.subdata(in: counterStart..<ciphertextStart)
        let counter = Self.readCounter(counterBytes)
        guard counter < Self.packetLimit else {
            rejectedValue += 1
            throw RtcAudioError.malformed
        }
        if isReplay(counter) {
            rejectedValue += 1
            throw RtcAudioError.replay
        }

        let tagStart = packet.index(packet.endIndex, offsetBy: -16)
        let ciphertext = packet.subdata(in: ciphertextStart..<tagStart)
        let tag = packet.subdata(in: tagStart..<packet.endIndex)
        let aad = Data([type.rawValue]) + counterBytes
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Self.nonce(counterBytes)),
                                            ciphertext: ciphertext, tag: tag)
            plaintext = try AES.GCM.open(box, using: recvKey, authenticating: aad)
        } catch {
            rejectedValue += 1
            throw RtcAudioError.authFailed
        }

        markReceived(counter)
        return (type, plaintext)
    }

    private func isReplay(_ counter: UInt64) -> Bool {
        guard let highestReceived else { return false }
        if counter > highestReceived { return false }
        let distance = highestReceived - counter
        guard distance < Self.replayWindowSize else { return true }
        let bit = UInt64(1) << UInt64(distance % 64)
        return receivedWindow[Int(distance / 64)] & bit != 0
    }

    private func markReceived(_ counter: UInt64) {
        guard let highestReceived else {
            self.highestReceived = counter
            receivedWindow[0] = 1
            return
        }

        if counter > highestReceived {
            let distance = Int(counter - highestReceived)
            if distance >= Int(Self.replayWindowSize) {
                for index in 0..<receivedWindow.count { receivedWindow[index] = 0 }
            } else {
                let wordShift = distance / 64
                let bitShift = distance % 64
                for index in stride(from: 3, through: 0, by: -1) {
                    let source = index - wordShift
                    var shifted: UInt64 = 0
                    if source >= 0 {
                        shifted = receivedWindow[source] << UInt64(bitShift)
                        if bitShift > 0, source > 0 {
                            shifted |= receivedWindow[source - 1] >> UInt64(64 - bitShift)
                        }
                    }
                    receivedWindow[index] = shifted
                }
            }
            self.highestReceived = counter
            receivedWindow[0] |= 1
        } else {
            let distance = Int(highestReceived - counter)
            receivedWindow[distance / 64] |= UInt64(1) << UInt64(distance % 64)
        }
    }

    private static func counterBytes(_ counter: UInt64) -> Data {
        var bytes = Data(count: 8)
        for index in 0..<8 {
            bytes[index] = UInt8(truncatingIfNeeded: counter >> UInt64((7 - index) * 8))
        }
        return bytes
    }

    private static func readCounter(_ bytes: Data) -> UInt64 {
        var value: UInt64 = 0
        for byte in bytes { value = (value << 8) | UInt64(byte) }
        return value
    }

    private static func nonce(_ counterBytes: Data) -> Data { Data([0, 0, 0, 0]) + counterBytes }
}

/// Reuses one RTC packet counter per exact link session, replacing it on every re-handshake.
struct RtcAudioCipherCache {
    private var session: SecureSession?
    private var cipher: RtcAudioCipher?

    mutating func cipher(for session: SecureSession) -> RtcAudioCipher {
        if self.session === session, let cipher { return cipher }
        let cipher = session.rtcAudioCipher()
        self.session = session
        self.cipher = cipher
        return cipher
    }

    mutating func reset() {
        session = nil
        cipher = nil
    }
}

/// Channel liveness measured in caller-supplied milliseconds.
public struct RtcHealth: Sendable {
    private var open = false
    private var lastReceivedAt: Int64?
    private var lastObservedAt: Int64?
    private var closeTime: Int64?

    public init() {}

    public mutating func channelOpened(at: Int64) {
        open = true
        lastReceivedAt = nil
        lastObservedAt = at
        closeTime = nil
    }

    /// Marks a close at the most recently supplied clock value. Use the `at:` overload when the exact close time is available.
    public mutating func channelClosed() { channelClosed(at: lastObservedAt ?? 0) }

    public mutating func channelClosed(at: Int64) {
        if open { closeTime = at }
        open = false
        lastObservedAt = at
    }

    public mutating func received(at: Int64) {
        lastObservedAt = at
        if open { lastReceivedAt = at }
    }

    public func isHealthy(at now: Int64) -> Bool {
        guard open, let lastReceivedAt, now >= lastReceivedAt else { return false }
        return now - lastReceivedAt <= 1_000
    }

    public func unhealthyFor(at now: Int64) -> Int64? {
        guard let lastReceivedAt else { return nil }
        guard !isHealthy(at: now) else { return nil }

        let staleAt = lastReceivedAt + 1_000
        let unhealthyAt: Int64
        if let closeTime, closeTime < staleAt {
            unhealthyAt = closeTime
        } else {
            unhealthyAt = staleAt
        }
        return max(0, now - unhealthyAt)
    }
}

public enum RtcRetry {
    public static func delay(attempt: Int) -> Int64 {
        switch attempt {
        case ...0: return 2_000
        case 1: return 4_000
        case 2: return 8_000
        default: return 15_000
        }
    }
}
