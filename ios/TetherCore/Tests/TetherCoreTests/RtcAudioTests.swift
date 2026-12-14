#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@_spi(TetherApp) @testable import TetherCore

final class RtcAudioTests: XCTestCase {
    private let c2pRecordKey = Data(repeating: 0x11, count: 32)
    private let p2cRecordKey = Data(repeating: 0x22, count: 32)

    func testAudioAndKeepalivePacketsRoundTrip() throws {
        let client = RtcAudioCipher(sendRecordKey: c2pRecordKey, recvRecordKey: p2cRecordKey)
        let phone = RtcAudioCipher(sendRecordKey: p2cRecordKey, recvRecordKey: c2pRecordKey)
        let audio = Data([1, 2, 3, 4])

        let audioPacket = try client.seal(.audio, audio)
        let keepalivePacket = try client.seal(.keepalive, Data())

        let (audioType, audioPlaintext) = try phone.open(audioPacket)
        XCTAssertEqual(audioType, .audio)
        XCTAssertEqual(audioPlaintext, audio)
        let (keepaliveType, keepalivePlaintext) = try phone.open(keepalivePacket)
        XCTAssertEqual(keepaliveType, .keepalive)
        XCTAssertEqual(keepalivePlaintext, Data())
        XCTAssertEqual(client.sendCounter, 2)
    }

    func testTamperedTypeCounterCiphertextAndTagFailAuthentication() throws {
        let sender = RtcAudioCipher(sendRecordKey: c2pRecordKey, recvRecordKey: p2cRecordKey)
        let packet = try sender.seal(.audio, Data([1, 2, 3]))
        let mutations: [(String, (inout Data) -> Void)] = [
            ("type", { $0[0] = RtcPacketType.keepalive.rawValue }),
            ("counter", { $0[8] ^= 1 }),
            ("ciphertext", { $0[9] ^= 1 }),
            ("tag", { $0[$0.count - 1] ^= 1 }),
        ]

        for (name, mutate) in mutations {
            var tampered = packet
            mutate(&tampered)
            let receiver = RtcAudioCipher(sendRecordKey: p2cRecordKey, recvRecordKey: c2pRecordKey)
            XCTAssertThrowsError(try receiver.open(tampered), name) {
                XCTAssertEqual($0 as? RtcAudioError, .authFailed, name)
            }
            XCTAssertEqual(receiver.rejected, 1, name)
        }
    }

    func testMalformedAndReplayedPacketsAreRejectedAndCounted() throws {
        let sender = RtcAudioCipher(sendRecordKey: c2pRecordKey, recvRecordKey: p2cRecordKey)
        let receiver = RtcAudioCipher(sendRecordKey: p2cRecordKey, recvRecordKey: c2pRecordKey)
        let packet = try sender.seal(.audio, Data([1]))

        XCTAssertThrowsError(try receiver.open(Data(repeating: 0, count: 24))) {
            XCTAssertEqual($0 as? RtcAudioError, .malformed)
        }
        XCTAssertEqual(try receiver.open(packet).1, Data([1]))
        XCTAssertThrowsError(try receiver.open(packet)) {
            XCTAssertEqual($0 as? RtcAudioError, .replay)
        }
        XCTAssertEqual(receiver.rejected, 2)
    }

    func testOutOfOrderPacketsInsideReplayWindowAreAcceptedOnlyOnce() throws {
        let sender = RtcAudioCipher(sendRecordKey: c2pRecordKey, recvRecordKey: p2cRecordKey)
        let receiver = RtcAudioCipher(sendRecordKey: p2cRecordKey, recvRecordKey: c2pRecordKey)
        let packets = try (0..<257).map { try sender.seal(.audio, Data([UInt8($0 & 0xff)])) }

        for counter in stride(from: 256, through: 1, by: -1) {
            XCTAssertEqual(try receiver.open(packets[counter]).1, Data([UInt8(counter & 0xff)]))
        }
        XCTAssertThrowsError(try receiver.open(packets[200])) {
            XCTAssertEqual($0 as? RtcAudioError, .replay)
        }
        XCTAssertThrowsError(try receiver.open(packets[0])) {
            XCTAssertEqual($0 as? RtcAudioError, .replay)
        }
        XCTAssertEqual(receiver.rejected, 2)
    }

    func testRtcCipherUsesTheSessionRecordKeysInEachDirection() throws {
        let clientSession = SecureSession(sendKey: c2pRecordKey, recvKey: p2cRecordKey)
        let phoneSession = SecureSession(sendKey: p2cRecordKey, recvKey: c2pRecordKey)
        let packet = try clientSession.rtcAudioCipher().seal(.audio, Data([7, 8]))

        XCTAssertEqual(try phoneSession.rtcAudioCipher().open(packet).1, Data([7, 8]))
    }

    func testRtcCipherCacheIsBoundToSessionInstance() throws {
        let newC2pKey = Data(repeating: 0x33, count: 32)
        let newP2cKey = Data(repeating: 0x44, count: 32)
        let firstSession = SecureSession(sendKey: c2pRecordKey, recvKey: p2cRecordKey)
        let secondSession = SecureSession(sendKey: newC2pKey, recvKey: newP2cKey)
        var cache = RtcAudioCipherCache()

        let firstCipher = cache.cipher(for: firstSession)
        XCTAssertTrue(firstCipher === cache.cipher(for: firstSession))
        let secondCipher = cache.cipher(for: secondSession)
        XCTAssertFalse(firstCipher === secondCipher)
        XCTAssertTrue(secondCipher === cache.cipher(for: secondSession))

        let packet = try secondCipher.seal(.audio, Data([9, 10]))
        let secondReceiver = RtcAudioCipher(sendRecordKey: newP2cKey, recvRecordKey: newC2pKey)
        XCTAssertEqual(try secondReceiver.open(packet).1, Data([9, 10]))
        XCTAssertThrowsError(try firstCipher.open(packet)) {
            XCTAssertEqual($0 as? RtcAudioError, .authFailed)
        }
    }

    func testRtcHealthTracksHealthyWindowStalenessAndClosure() {
        var health = RtcHealth()
        XCTAssertFalse(health.isHealthy(at: 100))
        XCTAssertNil(health.unhealthyFor(at: 100))

        health.channelOpened(at: 100)
        XCTAssertFalse(health.isHealthy(at: 100))
        XCTAssertNil(health.unhealthyFor(at: 100))
        health.received(at: 500)
        XCTAssertTrue(health.isHealthy(at: 1_500))
        XCTAssertNil(health.unhealthyFor(at: 1_500))
        XCTAssertFalse(health.isHealthy(at: 1_501))
        XCTAssertEqual(health.unhealthyFor(at: 1_501), 1)

        health.channelOpened(at: 2_000)
        health.received(at: 2_100)
        health.channelClosed(at: 2_400)
        XCTAssertFalse(health.isHealthy(at: 2_400))
        XCTAssertEqual(health.unhealthyFor(at: 2_450), 50)
    }

    func testRelayDropKeepsRtcOnlyForActiveRelayCalls() {
        XCTAssertEqual(RtcRelayContinuityPolicy.linkDropAction(callActive: true, overRelay: true), .keepRtc)
        XCTAssertEqual(RtcRelayContinuityPolicy.linkDropAction(callActive: true, overRelay: false), .stopRtc)
        XCTAssertEqual(RtcRelayContinuityPolicy.linkDropAction(callActive: false, overRelay: true), .stopRtc)
    }

    func testLinkBackReattachesAnOpenHealthyRtcChannelAndReoffersOtherwise() {
        XCTAssertEqual(RtcRelayContinuityPolicy.linkBackAction(dataChannelOpen: true, rtcHealthy: true), .reattach)
        XCTAssertEqual(RtcRelayContinuityPolicy.linkBackAction(dataChannelOpen: false, rtcHealthy: true), .reoffer)
        XCTAssertEqual(RtcRelayContinuityPolicy.linkBackAction(dataChannelOpen: true, rtcHealthy: false), .reoffer)
    }

    func testGraceEndsCallOnlyWhenDisconnectedAndRtcAudioIsStale() {
        XCTAssertFalse(RtcRelayContinuityPolicy.shouldEndCallAfterGrace(
            linkConnected: true, nowMilliseconds: 11_000, lastRtcAudioAt: nil))
        XCTAssertFalse(RtcRelayContinuityPolicy.shouldEndCallAfterGrace(
            linkConnected: false, nowMilliseconds: 10_999, lastRtcAudioAt: 8_000))
        XCTAssertTrue(RtcRelayContinuityPolicy.shouldEndCallAfterGrace(
            linkConnected: false, nowMilliseconds: 11_000, lastRtcAudioAt: 8_000))
        XCTAssertTrue(RtcRelayContinuityPolicy.shouldEndCallAfterGrace(
            linkConnected: false, nowMilliseconds: 11_000, lastRtcAudioAt: nil))
    }

    func testRetryDelaySchedule() {
        XCTAssertEqual((0...4).map(RtcRetry.delay(attempt:)), [500, 1_000, 2_000, 4_000, 4_000])
        XCTAssertEqual(RtcRetry.setupTimeoutMilliseconds, 6_000)
    }

    func testUnhealthyWindowExpiresAfter1500Milliseconds() {
        var health = RtcHealth()
        health.channelOpened(at: 0)
        health.received(at: 0)

        XCTAssertEqual(health.unhealthyFor(at: 2_499), 1_499)
        XCTAssertEqual(health.unhealthyFor(at: 2_500), RtcRetry.unhealthyTimeoutMilliseconds)
    }

    func testIceRestartGetsTwoSecondsBeforeFailingAndRunsOnce() {
        var policy = RtcIceRestartPolicy()

        XCTAssertEqual(policy.disconnected(at: 100), .restart)
        XCTAssertFalse(policy.shouldFail(at: 2_099))
        XCTAssertEqual(policy.disconnected(at: 1_000), .wait)
        XCTAssertTrue(policy.shouldFail(at: 2_100))

        policy.recovered()
        XCTAssertFalse(policy.shouldFail(at: 5_000))
        XCTAssertEqual(policy.disconnected(at: 5_000), .fail)
    }

    func testRelayAudioBacklogDropsAfterThreeInflightFrames() {
        var backlog = RelayAudioBacklog()
        for _ in 0..<3 {
            _ = backlog.handedToSocket(frameCount: 1, at: 100)
        }

        XCTAssertFalse(backlog.shouldDropNewFrame(at: 100))
        _ = backlog.handedToSocket(frameCount: 1, at: 100)
        XCTAssertTrue(backlog.shouldDropNewFrame(at: 100))
    }

    func testRelayAudioBacklogDropsWhenOldestFrameIsOlderThan200Milliseconds() {
        var backlog = RelayAudioBacklog()
        _ = backlog.handedToSocket(frameCount: 1, at: 100)

        XCTAssertFalse(backlog.shouldDropNewFrame(at: 300))
        XCTAssertTrue(backlog.shouldDropNewFrame(at: 301))
    }

    func testRelayAudioBacklogClearsFramesWhenSocketSendCompletes() throws {
        var backlog = RelayAudioBacklog()
        let sendID = try XCTUnwrap(backlog.handedToSocket(frameCount: 2, at: 100))

        backlog.sendCompleted(sendID)

        XCTAssertEqual(backlog.inFlightFrames, 0)
        XCTAssertFalse(backlog.shouldDropNewFrame(at: 500))
    }

    func testAudioFramesOlderThan200MillisecondsAreLateAcrossSequenceWrap() {
        XCTAssertFalse(AudioFrameSequenceWindow.isLate(seq: 1, latestSeq: 11))
        XCTAssertTrue(AudioFrameSequenceWindow.isLate(seq: 0, latestSeq: 11))
        XCTAssertTrue(AudioFrameSequenceWindow.isLate(seq: 65_530, latestSeq: 5))
    }
    func testReceivedLateSequenceDuplicateIsNotClassifiedAsLate() {
        var window = AudioFrameSequenceWindow()

        XCTAssertEqual(window.observe(65_530), .first)
        XCTAssertEqual(window.observe(5), .advanced(gap: 11))
        XCTAssertEqual(window.observe(65_530), .duplicate)
    }

    func testNeverReceivedSequenceMoreThanTenFramesBehindIsLate() {
        var window = AudioFrameSequenceWindow()

        XCTAssertEqual(window.observe(65_530), .first)
        XCTAssertEqual(window.observe(5), .advanced(gap: 11))
        XCTAssertEqual(window.observe(65_529), .late)
    }

    func testRtcSignalAndCandidateRoundTripAndIDValidation() throws {
        let signal = RtcSignal(k: "cand", id: "route_1-a", sdp: nil,
                               c: RtcCandidate(sdpMid: "audio", sdpMLineIndex: 0,
                                               candidate: "candidate:1 1 UDP 1 127.0.0.1 9 typ host"))
        let encoded = try JSONEncoder().encode(signal)
        XCTAssertEqual(try JSONDecoder().decode(RtcSignal.self, from: encoded), signal)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(fields["k"] as? String, "cand")
        XCTAssertEqual(fields["id"] as? String, "route_1-a")
        XCTAssertTrue(RtcSignal.isValidID("a"))
        XCTAssertTrue(RtcSignal.isValidID(String(repeating: "A", count: 32)))
        XCTAssertFalse(RtcSignal.isValidID(String(repeating: "a", count: 33)))
        XCTAssertFalse(RtcSignal.isValidID("a b"))
        XCTAssertFalse(RtcSignal.isValidID(""))
    }

    func testRelayCallStallPolicyUsesInclusiveThreshold() {
        var policy = RelayCallStallPolicy()
        XCTAssertFalse(policy.shouldReconnect(now: 1_000, silenceMilliseconds: 1_999, rtcCarryingAudio: false))
        XCTAssertTrue(policy.shouldReconnect(now: 1_000, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
    }

    func testRelayCallStallPolicyWaitsWhileRtcCarriesAudio() {
        var policy = RelayCallStallPolicy()
        XCTAssertFalse(policy.shouldReconnect(now: 1_000, silenceMilliseconds: 2_000, rtcCarryingAudio: true))
    }

    func testRelayCallStallPolicyRejectsMissingSilenceMeasurement() {
        var policy = RelayCallStallPolicy()
        XCTAssertFalse(policy.shouldReconnect(now: 1_000, silenceMilliseconds: nil, rtcCarryingAudio: false))
    }

    func testRelayCallStallPolicyCooldownBoundary() {
        var policy = RelayCallStallPolicy()
        XCTAssertTrue(policy.shouldReconnect(now: 1_000, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
        XCTAssertFalse(policy.shouldReconnect(now: 8_999, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
        XCTAssertTrue(policy.shouldReconnect(now: 9_000, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
    }

    func testResetRelayCallStallPolicyClearsCooldown() {
        var policy = RelayCallStallPolicy()
        XCTAssertTrue(policy.shouldReconnect(now: 1_000, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
        policy.reset()
        XCTAssertTrue(policy.shouldReconnect(now: 1_001, silenceMilliseconds: 2_000, rtcCarryingAudio: false))
    }

    func testSharedRtcAudioVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vectors", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let vectors = try XCTUnwrap(root["rtc_audio"] as? [String: Any])
        let c2pKey = try XCTUnwrap(vectors["c2p_record_key"] as? String).hexData
        let p2cKey = try XCTUnwrap(vectors["p2c_record_key"] as? String).hexData
        XCTAssertEqual(RtcAudioCipher.deriveKey(c2pKey).rawData.hexString,
                       try XCTUnwrap(vectors["c2p_derived_key"] as? String))
        XCTAssertEqual(RtcAudioCipher.deriveKey(p2cKey).rawData.hexString,
                       try XCTUnwrap(vectors["p2c_derived_key"] as? String))

        let sender = RtcAudioCipher(sendRecordKey: c2pKey, recvRecordKey: p2cKey)
        let receiver = RtcAudioCipher(sendRecordKey: p2cKey, recvRecordKey: c2pKey)
        let packets = try XCTUnwrap(vectors["packets"] as? [[String: Any]])
        XCTAssertEqual(packets.count, 3)
        for (counter, vector) in packets.enumerated() {
            XCTAssertEqual(vector["ctr"] as? Int, counter)
            let packet = try XCTUnwrap(vector["packet"] as? String).hexData
            let expectedPlaintext = try XCTUnwrap(vector["plaintext"] as? String).hexData
            let expectedType = try XCTUnwrap(vector["type"] as? String)
            let (type, plaintext) = try receiver.open(packet)
            XCTAssertEqual(type, expectedType == "audio" ? .audio : .keepalive)
            XCTAssertEqual(plaintext, expectedPlaintext)
            XCTAssertEqual(try sender.seal(type, plaintext), packet)
        }
    }
}

private extension String {
    var hexData: Data {
        var result = Data()
        var index = startIndex
        while index < endIndex {
            let next = self.index(index, offsetBy: 2)
            result.append(UInt8(self[index..<next], radix: 16)!)
            index = next
        }
        return result
    }
}

private extension SymmetricKey {
    var rawData: Data { withUnsafeBytes { Data($0) } }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
