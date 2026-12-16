import XCTest
import TetherCore
@testable import Tether

/// Calls over the link (protocol §5): call.state / call.list / call.dialed / audio.start / audio.stop as the Android
/// phone sends them, fed through `AppModel.received`, and the call.* messages the iPhone sends from CallKit's actions
/// (the `perform…` handlers CallKit's provider callbacks call).
@MainActor
final class CallSignallingTests: XCTestCase {
    var m: AppModel { AppModel.shared }
    private var sent: SentRecorder!

    override func setUp() async throws {
        await MainActor.run {
            AppModel.shared.resetForTests()
            let c = AppModel.shared.calls
            c.providerDidReset(c.provider)
            c.linkLost()
            sent = SentRecorder(AppModel.shared)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            AppModel.shared.calls.linkLost()
            AppModel.shared.resetForTests()
        }
    }

    private func state(_ cid: String, _ state: String, dir: String = "in", extra: String = "") -> (MessageHeader, Data) {
        wireJSON(MsgType.callState, #"{"cid":"\#(cid)","num":"+10000000001","state":"\#(state)","dir":"\#(dir)","hold":true\#(extra)}"#)
    }

    // MARK: incoming

    /// Ringing → answered here (call.answer) → active; mute, hold, keypad digits and hang-up each send their message.
    func testIncomingCallFromRingToEnd() throws {
        feed(m, state("c1", "ringing"))
        XCTAssertEqual(m.activeCalls["c1"]?.state, "ringing")
        XCTAssertTrue(m.extensionPort.inCall)
        let screen = try XCTUnwrap(m.callScreen)
        XCTAssertEqual(screen.state, "ringing")
        XCTAssertTrue(screen.incoming)
        XCTAssertEqual(m.calls.cid(for: screen.uuid), "c1")

        m.calls.performAnswer(screen.uuid)
        sent.last(MsgType.callAnswer)!.body(is: #"{"cid":"c1"}"#)
        feed(m, state("c1", "active", extra: #","since":1763800000000"#))
        XCTAssertEqual(m.callScreen?.state, "active")
        XCTAssertNotNil(m.callScreen?.connectedAt)
        XCTAssertNil(sent.last(MsgType.callEnd))

        m.calls.performMute(screen.uuid, true)
        sent.last(MsgType.callMute)!.body(is: #"{"on":true}"#)
        XCTAssertEqual(m.callScreen?.muted, true)
        XCTAssertTrue(m.calls.performHold(screen.uuid, true))
        sent.last(MsgType.callHold)!.body(is: #"{"cid":"c1","on":true}"#)
        XCTAssertEqual(m.callScreen?.held, true)
        m.calls.performDtmf(screen.uuid, "1#")
        XCTAssertEqual(sent.of(MsgType.callDtmf).map { $0.b["d"] as? String }, ["1", "#"])
        sent.of(MsgType.callDtmf).first!.body(is: #"{"cid":"c1","d":"1"}"#)

        m.calls.performEnd(screen.uuid)
        sent.last(MsgType.callEnd)!.body(is: #"{"cid":"c1"}"#)
        XCTAssertNil(sent.last(MsgType.callReject))
        XCTAssertNil(m.callScreen)
    }

    /// Declining a ringing call sends call.reject; a late "ringing" for it (sent before the phone heard us) is dropped.
    func testDeclineSendsRejectAndLateRingIsDropped() throws {
        feed(m, state("c2", "ringing"))
        let uuid = try XCTUnwrap(m.callScreen?.uuid)
        m.calls.performEnd(uuid)
        sent.last(MsgType.callReject)!.body(is: #"{"cid":"c2"}"#)
        XCTAssertNil(sent.last(MsgType.callEnd))
        feed(m, state("c2", "ringing"))
        XCTAssertNil(m.callScreen, "the hung-up call does not ring again")
        feed(m, state("c2", "ended", extra: #","cause":"rejected""#))
        XCTAssertNil(m.activeCalls["c2"])
        XCTAssertFalse(m.extensionPort.inCall)
    }

    /// A ringing call that ends unanswered leaves no call screen and no active call.
    func testMissedRingEnds() {
        feed(m, state("c3", "ringing"))
        XCTAssertNotNil(m.callScreen)
        feed(m, state("c3", "ended", extra: #","cause":"missed""#))
        XCTAssertNil(m.callScreen)
        XCTAssertTrue(m.activeCalls.isEmpty)
    }

    // MARK: ringback (wire field `alerting`)

    /// Silent while the Android phone says the far end does not ring yet, ringback once it rings; a repeated "dialing"
    /// after the call connected never switches it on again (#64).
    func testRingbackFollowsAlerting() {
        feed(m, state("c6", "dialing", dir: "out", extra: #","alerting":false"#))
        XCTAssertTrue(m.audio.ringback, "the dial is followed")
        let now = CallAudio.ringClockNow()
        XCTAssertEqual(m.audio.ringbackGate.alerting, false)
        XCTAssertFalse(m.audio.ringbackGate.plays(now: now + 60), "the phone follows the progress: no fallback")
        feed(m, state("c6", "dialing", dir: "out", extra: #","alerting":true"#))
        XCTAssertTrue(m.audio.ringbackGate.plays(now: now), "the far end rings")
        feed(m, state("c6", "active", dir: "out"))
        XCTAssertFalse(m.audio.ringback)
        feed(m, state("c6", "dialing", dir: "out", extra: #","alerting":true"#))
        XCTAssertFalse(m.audio.ringbackGate.plays(now: now + 1), "never again for this call")
    }

    /// An Android phone that never says (older app, no precise call state): the ringback starts 3 s after the dial.
    func testRingbackFallbackWithoutAlerting() {
        feed(m, state("c7", "dialing", dir: "out"))
        let now = CallAudio.ringClockNow()
        XCTAssertNil(m.audio.ringbackGate.alerting)
        XCTAssertFalse(m.audio.ringbackGate.plays(now: now))
        XCTAssertTrue(m.audio.ringbackGate.plays(now: now + RingbackGate.fallbackSeconds))
    }

    // MARK: ended with a tone (wire field `tone`)

    /// An outgoing call that ends busy keeps its screen with the tone; a congestion tone likewise. Ending it stops it.
    func testEndedCallToneFromTheWire() throws {
        feed(m, state("c4", "dialing", dir: "out"))
        XCTAssertEqual(m.callScreen?.state, "dialing")
        XCTAssertTrue(m.audio.ringback, "our ringback while dialing")
        feed(m, state("c4", "ended", dir: "out", extra: #","cause":"BUSY","tone":"busy""#))
        XCTAssertEqual(m.callScreen?.state, "ended")
        XCTAssertEqual(m.callScreen?.endTone, .busy)
        XCTAssertFalse(m.audio.ringback)
        XCTAssertTrue(m.activeCalls.isEmpty)
        m.calls.end(try XCTUnwrap(m.callScreen?.uuid))
        XCTAssertNil(m.callScreen)

        feed(m, state("c5", "active", dir: "out"))
        feed(m, state("c5", "ended", dir: "out", extra: #","tone":"congestion""#))
        XCTAssertEqual(m.callScreen?.endTone, .congestion)
    }

    /// "ended" (the short beep) and no tone at all end the call at once.
    func testEndedWithoutPlayedToneEndsAtOnce() {
        feed(m, state("c6", "active", dir: "out"))
        feed(m, state("c6", "ended", dir: "out", extra: #","tone":"ended""#))
        XCTAssertNil(m.callScreen)
        feed(m, state("c7", "active", dir: "out"))
        feed(m, state("c7", "ended", dir: "out"))
        XCTAssertNil(m.callScreen)
    }

    // MARK: elsewhere / where, call.take

    /// A call whose audio is on another client: no call screen here, listed with the other client's name; Move here
    /// sends call.take, and the call shows here once the Android phone re-sends it without `elsewhere`.
    func testElsewhereAndMoveHere() {
        feed(m, state("c8", "active", extra: #","elsewhere":true,"where":"Android client""#))
        XCTAssertNil(m.callScreen)
        XCTAssertEqual(m.remoteCalls.map(\.cid), ["c8"])
        XCTAssertEqual(m.remoteCalls.first?.at, "Android client")
        XCTAssertNotNil(m.activeCalls["c8"])
        m.calls.take("c8")
        sent.last(MsgType.callTake)!.body(is: #"{"cid":"c8"}"#)
        XCTAssertNil(m.calls.remote["c8"])
        feed(m, state("c8", "active"))
        XCTAssertTrue(m.remoteCalls.isEmpty)
        XCTAssertEqual(m.callScreen?.state, "active")
        m.calls.take("unknown")
        XCTAssertEqual(sent.of(MsgType.callTake).count, 1, "only calls listed as elsewhere can be taken")
    }

    /// A call ringing here that another client answers stops ringing here and moves to the "elsewhere" list.
    func testAnsweredOnAnotherClientStopsRingingHere() {
        feed(m, state("c9", "ringing"))
        XCTAssertNotNil(m.callScreen)
        feed(m, state("c9", "active", extra: #","elsewhere":true,"where":"iPad""#))
        XCTAssertNil(m.callScreen)
        XCTAssertEqual(m.remoteCalls.map(\.cid), ["c9"])
        feed(m, state("c9", "ended"))
        XCTAssertTrue(m.remoteCalls.isEmpty)
        XCTAssertTrue(m.activeCalls.isEmpty)
    }

    // MARK: call.list

    /// A short link drop keeps a local call; after reconnect, call.list removes it if the Android phone ended it.
    func testCallListAfterReconnect() {
        feed(m, state("c10", "active", dir: "out"))
        XCTAssertTrue(m.extensionPort.inCall)
        linkUp(m)
        m.linkChanged(.searching)   // the link drops during the call; the call ends on the Android phone meanwhile
        XCTAssertNotNil(m.callScreen, "the local call stays through the reconnect grace")
        linkUp(m)
        feed(m, wireJSON(MsgType.callList, #"{"calls":[]}"#))
        XCTAssertTrue(m.activeCalls.isEmpty, "the ended call is not kept as active")
        XCTAssertFalse(m.extensionPort.inCall)
        XCTAssertNil(m.callScreen)
        feed(m, wireJSON(MsgType.callList, #"{"calls":[{"cid":"c11","num":"+10000000002","state":"active","dir":"in","hold":true}]}"#))
        XCTAssertEqual(Array(m.activeCalls.keys), ["c11"])
        XCTAssertEqual(m.callScreen?.state, "active")
        XCTAssertTrue(m.extensionPort.inCall)
    }

    // MARK: call.dial → call.dialed

    /// Dialing sends call.dial; a refusal ends the call here and says why.
    func testDialRefused() {
        linkUp(m)
        let uuid = UUID()
        m.callScreen = CallScreen(uuid: uuid, number: "+10000000005", name: nil, state: "dialing", incoming: false, sub: nil)
        m.calls.performStart(uuid, number: "+10000000005")
        let dial = sent.last(MsgType.callDial)!
        XCTAssertTrue(dial.expectReply)
        dial.body(is: #"{"num":"+10000000005"}"#)
        feed(m, wireJSON(MsgType.callDialed, #"{"ok":false,"err":"no service"}"#, re: dial.id))
        XCTAssertNil(m.callScreen)
        XCTAssertTrue(m.lastError?.contains("no service") == true)
        XCTAssertFalse(m.audio.ringback)
    }

    /// An accepted dial: the call the Android phone then reports takes over this call screen (same CallKit call).
    func testDialAcceptedBindsTheReportedCall() {
        linkUp(m)
        let uuid = UUID()
        m.callScreen = CallScreen(uuid: uuid, number: "+10000000005", name: nil, state: "dialing", incoming: false, sub: nil)
        m.calls.performStart(uuid, number: "+10000000005")
        let dial = sent.last(MsgType.callDial)!
        feed(m, wireJSON(MsgType.callDialed, #"{"ok":true}"#, re: dial.id))
        XCTAssertNil(m.lastError)
        feed(m, wireJSON(MsgType.callState, #"{"cid":"c12","num":"+10000000005","state":"dialing","dir":"out","hold":true}"#))
        XCTAssertEqual(m.callScreen?.uuid, uuid)
        XCTAssertEqual(m.calls.cid(for: uuid), "c12")
        XCTAssertEqual(sent.of(MsgType.callDial).count, 1)
        m.calls.performEnd(uuid)
        sent.last(MsgType.callEnd)!.body(is: #"{"cid":"c12"}"#)
    }

    /// A dial placed while the link is down is not lost: it says "Connecting…" and goes out once the link is up.
    func testDialWhileLinkDownGoesOutWhenTheLinkIsUp() {
        let uuid = UUID()
        m.callScreen = CallScreen(uuid: uuid, number: "+10000000005", name: nil, state: "dialing", incoming: false, sub: nil)
        m.calls.performStart(uuid, number: "+10000000005")
        XCTAssertTrue(sent.of(MsgType.callDial).isEmpty)
        XCTAssertTrue(m.dialWaitingForLink)
        linkUp(m)
        XCTAssertEqual(sent.of(MsgType.callDial).count, 1)
        sent.last(MsgType.callDial)!.body(is: #"{"num":"+10000000005"}"#)
        XCTAssertFalse(m.dialWaitingForLink)
        m.calls.performEnd(uuid)
    }

    /// Hung up before the link came back: the dial never reaches the Android phone, and nothing is ended there.
    func testDialHungUpWhileWaitingForTheLinkIsNeverSent() {
        let uuid = UUID()
        m.callScreen = CallScreen(uuid: uuid, number: "+10000000005", name: nil, state: "dialing", incoming: false, sub: nil)
        m.calls.performStart(uuid, number: "+10000000005")
        m.calls.performEnd(uuid)
        XCTAssertFalse(m.dialWaitingForLink)
        linkUp(m)
        XCTAssertTrue(sent.of(MsgType.callDial).isEmpty)
        XCTAssertTrue(sent.of(MsgType.callEnd).isEmpty)
    }

    // MARK: audio.start / audio.stop

    /// audio.start picks the decoder the Android phone announced (Opus at its rate and bitrate, else G.711);
    /// audio.stop drops it.
    func testAudioStartAndStop() {
        feed(m, wireJSON(MsgType.audioStart, #"{"codec":"opus","rate":16000,"ms":20,"up":true,"bitrate":24000}"#))
        var a = m.audio.announcedForTests
        XCTAssertEqual(a.start, AudioStart(codec: "opus", rate: 16000, ms: 20, up: true, bitrate: 24000))
        XCTAssertEqual(a.codec, CallAudio.supportedCodecs.contains("opus") ? .opus : .pcmu)
        if a.codec == .opus { XCTAssertEqual(a.rate, 16000) }
        feed(m, wireJSON(MsgType.audioStart, #"{"codec":"pcmu","rate":8000,"ms":20,"up":false}"#))
        a = m.audio.announcedForTests
        XCTAssertEqual(a.codec, .pcmu)
        XCTAssertEqual(a.start?.up, false)
        XCTAssertNil(a.start?.bitrate)
        feed(m, wireJSON(MsgType.audioStop, "{}"))
        a = m.audio.announcedForTests
        XCTAssertNil(a.start)
        XCTAssertNil(a.codec)
    }

    /// audio.uplink (#64): the Android phone has no inject path, so the iPhone stops sending its microphone; the next
    /// audio.start (a relink, a new call) assumes it takes the voice again.
    func testAudioUplinkOffStopsTheMicrophoneUntilTheNextStart() {
        feed(m, wireJSON(MsgType.audioStart, #"{"codec":"opus","rate":16000,"ms":20,"up":true,"bitrate":24000}"#))
        XCTAssertTrue(m.audio.phoneTakesUplinkForTests)
        feed(m, wireJSON(MsgType.audioUplink, #"{"on":false}"#))
        XCTAssertFalse(m.audio.phoneTakesUplinkForTests)
        feed(m, wireJSON(MsgType.audioUplink, #"{"on":true,"future":1}"#))
        XCTAssertTrue(m.audio.phoneTakesUplinkForTests)
        feed(m, wireJSON(MsgType.audioUplink, #"{"on":false}"#))
        feed(m, wireJSON(MsgType.audioStart, #"{"codec":"opus","rate":16000,"ms":20,"up":true}"#))
        XCTAssertTrue(m.audio.phoneTakesUplinkForTests)
        // A body without `on` is refused, nothing changes.
        feed(m, wireJSON(MsgType.audioUplink, "{}"))
        XCTAssertTrue(m.audio.phoneTakesUplinkForTests)
        feed(m, wireJSON(MsgType.audioStop, "{}"))
    }
}
