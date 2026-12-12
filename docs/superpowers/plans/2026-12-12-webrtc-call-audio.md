# WebRTC call audio Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** During relay-transport calls, carry call audio over a WebRTC data channel (UDP, best ICE route incl. Cloudflare TURN) with instant per-frame fallback to the existing relay records.

**Architecture:** A pure per-session RTC audio cipher + health/retry logic lives in each platform's core (TetherCore Swift, android/core Kotlin) with cross-platform test vectors. Signaling rides the existing sealed control channel as message type `rtc`. Each app owns the WebRTC PeerConnection (library already added on branch `spike/route-test`) and plugs it into the link's audio send/receive as a side path.

**Tech Stack:** Swift 6 / CryptoKit (TetherCore), Kotlin / javax.crypto (android/core), WebRTC: `io.getstream:stream-webrtc-android:1.3.8` (Android app), `stasel/WebRTC` 159.0.0 (iOS app), Cloudflare TURN via existing relay endpoint.

**Spec:** `docs/superpowers/specs/2026-12-12-webrtc-call-audio-design.md`

## Global Constraints

- Repo root: `/Users/amirabbasvaziri/Development/projects/iphone_fuckup`, branch `webrtc-calls`. Always use absolute paths.
- Never install anything globally (no brew, npm -g, pip --user, gem). Toolchain: `source .tools/env.sh` (Android SDK/JDK), Xcode at /Applications/Xcode.app, Docker allowed.
- Implementers do NOT `git commit`; the controller commits each task.
- Packet: `type(1) | ctr(8 BE) | AES-256-GCM ct | tag(16)`; nonce `00 00 00 00 || ctr(8 BE)`; AAD `type || ctr(8 BE)`; types `1` audio, `2` keepalive.
- Key per direction: `HKDF-SHA256(ikm = that direction's record key, salt = UTF-8 "tether-rtc", info = UTF-8 "audio v1", L = 32)`.
- Replay window 256. Send counter fails closed at 2^32.
- Keepalive every 250 ms; healthy = channel open AND valid packet received within 1000 ms.
- iPhone attempt timeout 10 s; healthy→unhealthy for 3 s ⇒ close and retry; retry delays 2 s, 4 s, 8 s, then 15 s forever (until stop).
- Signaling message type string: `rtc`; body keys `k` ∈ {offer, answer, cand, bye}, `id` (≤32 chars `[A-Za-z0-9_-]`), `sdp`, `c` {`sdpMid`, `sdpMLineIndex`, `candidate`}.
- Data channel label `audio`, `ordered=false`, `maxRetransmits=0`, created by the iPhone. `iceTransportPolicy = all`.
- TURN: `POST {baseURL}/v1/rooms/{room}/turn?role=client|phone` with `Authorization: Bearer <role secret>`; any 2xx → `{"iceServers":[...]}`. On failure use only `stun:stun.cloudflare.com:3478`.
- Only active when the link transport is `relay`. A frame is sent on exactly one path.
- iPhone-visible strings must be localized in `ios/Tether/Resources/{en,fa}.lproj/Localizable.strings` and pass `python3 tools/check-translations.py`.
- Gates: TetherCore `cd ios/TetherCore && ./test.sh --scratch-path ../../.tools/swiftpm-tc`; Android `cd android && source ../.tools/env.sh && ./gradlew --console=plain :core:test :app:testDebugUnitTest :app:lintDebug :app:assembleDebug` (only the 2 pre-existing MissingPermission lint errors allowed); iOS app `cd ios && xcodebuild -project Tether.xcodeproj -scheme Tether -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath ../.tools/xcode-dd -skipMacroValidation -skipPackagePluginValidation -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO build`.

---

### Task 1: TetherCore RTC audio core (Swift)

**Files:**
- Create: `ios/TetherCore/Sources/TetherCore/RtcAudio.swift` (must compile on Linux: `#if canImport(CryptoKit) import CryptoKit #else import Crypto #endif`, like SecureSession.swift)
- Modify: `ios/TetherCore/Sources/TetherCore/SecureSession.swift` (keep the raw key bytes; add `public func rtcAudioCipher() -> RtcAudioCipher`)
- Modify: `ios/TetherCore/Sources/TetherCore/Messages.swift` (add `MsgType.rtc = "rtc"`, `public struct RtcSignal: Codable, Equatable, Sendable { k: String; id: String; sdp: String?; c: RtcCandidate? }`, `public struct RtcCandidate: Codable, Equatable, Sendable { sdpMid: String?; sdpMLineIndex: Int32; candidate: String }`, `RtcSignal.isValidID(_:)`)
- Modify: `ios/TetherCore/Sources/TetherCore/TetherLink.swift` (side path hook)
- Modify: `ios/TetherCore/Sources/tether-vectors/main.swift` (add `rtc_audio` section), regenerate `protocol/vectors.json` and copy to `ios/TetherCore/Tests/TetherCoreTests/vectors.json` and wherever Android reads `vectors.json` from (find with `grep -rn "vectors.json" android/*/build.gradle* android/*/src/test`)
- Test: `ios/TetherCore/Tests/TetherCoreTests/RtcAudioTests.swift`

**Interfaces (Produces):**
```swift
public enum RtcPacketType: UInt8 { case audio = 1, keepalive = 2 }
public final class RtcAudioCipher: @unchecked Sendable {      // thread-safe (NSLock)
    public init(sendRecordKey: Data, recvRecordKey: Data)     // derives the HKDF keys (Global Constraints)
    public func seal(_ type: RtcPacketType, _ plaintext: Data) throws -> Data   // increments send counter
    public func open(_ packet: Data) throws -> (RtcPacketType, Data)            // tag + replay check
    public private(set) var sendCounter: UInt64 { get }
    public private(set) var rejected: Int { get }             // bad tag / replay / malformed count
    static func deriveKey(_ recordKey: Data) -> SymmetricKey  // internal, used by vectors
}
public enum RtcAudioError: Error, Equatable { case malformed, authFailed, replay, exhausted }
public struct RtcHealth: Sendable {                           // pure, clock injected (ms)
    public init()
    public mutating func channelOpened(at: Int64)
    public mutating func channelClosed()
    public mutating func received(at: Int64)
    public func isHealthy(at: Int64) -> Bool                  // open && now - lastRx <= 1000
    public func unhealthyFor(at: Int64) -> Int64?             // ms since it was last healthy (nil if never healthy or healthy now)
}
public enum RtcRetry { public static func delay(attempt: Int) -> Int64 }  // attempt 0→2000, 1→4000, 2→8000, ≥3→15000
// SecureSession
public func rtcAudioCipher() -> RtcAudioCipher   // send = this session's send key, recv = its recv key
// TetherLink
public protocol AudioSidePath: AnyObject { func trySendAudio(_ frame: AudioFrame) -> Bool }  // true = sent on side path
public weak var audioSidePath: AudioSidePath?    // consulted first in sendAudio when transport == "relay"
public func rtcAudioCipher() -> RtcAudioCipher?  // new cipher bound to the current session; nil when not connected
public func deliverSideAudio(_ frame: AudioFrame) // hands a decrypted side-path frame to delegate.didReceiveAudio on the link queue
public var currentTransport: String? { get }      // "relay"/"l2cap"/"gatt" when connected, else nil
```
Note: `rtcAudioCipher()` on TetherLink must return the SAME instance for the same session (cache it per session; reset when the session ends), so the send counter never repeats within a session.

- [ ] Step 1: Write failing tests: round trip both types; tamper (flip a ct byte, tag byte, type byte, ctr byte) → `authFailed`; truncated (< 25 bytes) → `malformed`; replay of same packet → `replay`; out-of-order within 256 accepted once each; ctr ≤ highest−256 → `replay`; counter increments; client cipher (c2p,p2c) seals → phone cipher (p2c,c2p) opens; `RtcHealth` transitions with fake clock (never opened → unhealthy; open+rx at t → healthy until t+1000, unhealthy at t+1001; `unhealthyFor`); `RtcRetry.delay` values; `RtcSignal` JSON round trip and `isValidID` (33 chars false, `a b` false); vector test reading `rtc_audio` from vectors.json.
- [ ] Step 2: Run tests — expect compile failures.
- [ ] Step 3: Implement. In TetherLink.sendAudio: when `transport == "relay"` and `audioSidePath?.trySendAudio(frame) == true`, return before the relay drop-late check; otherwise unchanged.
- [ ] Step 4: `rtc_audio` vectors: fixed keys `bytes("tether test rtc c2p",32)`, `bytes("tether test rtc p2c",32)`; emit derived keys hex and 3 packets (audio ctr 0 with `AudioFrame(codec:.opus, seq:7, payload: 0x01..0x0a)`, keepalive ctr 1, audio ctr 2 seq 8) client→phone as hex, plus expected plaintexts. Regenerate with `swift run --scratch-path ../../.tools/swiftpm-tc tether-vectors ../../protocol/vectors.json` (from ios/TetherCore) and copy.
- [ ] Step 5: Gates: TetherCore tests green; Linux build `docker run --rm -v "$PWD":/src -v tether-swift-build:/build -w /src swift:6.0 swift build --build-path /build --target TetherCore` green; iOS app build green.

### Task 2: android/core RTC audio core (Kotlin)

**Files:**
- Create: `android/core/src/main/java/app/tether/core/RtcAudio.kt`
- Modify: `android/core/src/main/java/app/tether/core/Crypto.kt` (`SecureSession.rtcAudioCipher()`), `android/core/src/main/java/app/tether/core/Messages.kt` (`T.RTC = "rtc"` in the same object as AUDIO_START)
- Test: `android/core/src/test/java/app/tether/core/RtcAudioTest.kt`; extend `android/app/src/test/java/app/tether/core/ProtocolTest.kt` with the `rtc_audio` vectors (Task 1 already regenerated vectors.json).

**Interfaces (Produces):** Kotlin mirror of Task 1:
```kotlin
enum class RtcPacketType(val code: Int) { AUDIO(1), KEEPALIVE(2) }
class RtcAudioException(val reason: Reason) : Exception() { enum class Reason { MALFORMED, AUTH_FAILED, REPLAY, EXHAUSTED } }
class RtcAudioCipher(sendRecordKey: ByteArray, recvRecordKey: ByteArray) {   // thread-safe
    fun seal(type: RtcPacketType, plaintext: ByteArray): ByteArray
    fun open(packet: ByteArray): Pair<RtcPacketType, ByteArray>
    val sendCounter: Long; val rejected: Int
    companion object { fun deriveKey(recordKey: ByteArray): ByteArray }
}
class RtcHealth { fun channelOpened(at: Long); fun channelClosed(); fun received(at: Long); fun isHealthy(at: Long): Boolean; fun unhealthyFor(at: Long): Long? }
object RtcSignal { fun isValidId(id: String): Boolean }
// SecureSession
fun rtcAudioCipher(): RtcAudioCipher   // send = this session's send key, recv = recv key
```
- [ ] Steps: same tests as Task 1 in Kotlin (failing first), implement, vector test opens Task 1's packets with the phone-side cipher and matches derived keys + plaintexts; gate `:core:test :app:testDebugUnitTest`.

### Task 3: Android app RTC audio path (phone side)

**Files:**
- Create: `android/app/src/main/java/app/tether/relay/RtcAudioPath.kt` (reuse/extract the WebRTC plumbing from `RouteTestResponder.kt`: factory, TURN fetch, PC observer, candidate handling, route-from-stats; extract shared pieces into `android/app/src/main/java/app/tether/relay/WebRtcSupport.kt` used by both)
- Modify: `android/app/src/main/java/app/tether/link/Connection.kt` (side path: `@Volatile var audioSidePath: ((ByteArray) -> Boolean)?`; `sendAudio` calls it first when `transport.label == "relay"` and returns if true)
- Modify: `android/app/src/main/java/app/tether/link/Hub.kt` (handle `T.RTC` messages → path; `audio.stop` and `onClosed` → path.close; side-path audio → the same handler as `onAudio`; stats fields)
- Test: `android/app/src/test/java/app/tether/relay/RtcAudioPathTest.kt` (JVM, no WebRTC natives: test the pure routing/decision parts you factor out — e.g. `RtcAudioRouter` deciding send-on-rtc vs relay from `RtcHealth`, keepalive cadence, packet in → frame out via cipher, bad packets counted not thrown)

**Behaviour:** per spec §4 phone lifecycle. On offer (valid id): fetch TURN `role=phone` (bearer = phone secret from `RelayStore`), create PC (policy all), set remote, answer, trickle `cand` via `c.sendUrgent(Message(T.RTC, ...))`. On data channel open: start keepalive (250 ms, sealed type 2), mark health. Incoming binary: `cipher.open` → AUDIO → `AudioFrame` bytes to the existing uplink handler (`onUplink`/listener.onAudio path, same as relay), KEEPALIVE → health only; errors → counter. Send: Connection side path returns true only if `health.isHealthy(now)` and `dc.send` succeeded. Cipher: `connection.session!!.rtcAudioCipher()` created once per Connection (cache on the Connection). Stats line (existing call-stats log): append `path=<webrtc|relay> rtc_tx= rtc_rx= relay_tx= relay_rx= rtc_switches= rtc_rejected=`. LinkLog lines: `rtc: offer id=…`, `rtc: open route=…`, `rtc: closed id=… reason=…`.
- [ ] Gate: Android full gate (Global Constraints). Route test responder must still work (it now uses WebRtcSupport).

### Task 4: iOS app RTC audio path (client side)

**Files:**
- Create: `ios/Tether/Model/RtcAudioPath.swift` (reuse/extract WebRTC plumbing from `RouteTest.swift` into `ios/Tether/Model/WebRtcSupport.swift` used by both)
- Modify: `ios/Tether/Model/AppModel.swift` (own the path; `audio.start` with `link.currentTransport == "relay"` and switch on → `path.start()`; `audio.stop`, call end, link session change → `path.stop()`; incoming `rtc` control messages → path; set `link.audioSidePath = path`), `ios/Tether/Model/Stores.swift` (persisted `webrtcCallAudio: Bool` default true), `ios/Tether/Views/LinkViews.swift` (toggle "WebRTC call audio" in RelaySettingsSection), `ios/Tether/Views/InCallView.swift` (line `Audio: WebRTC · direct` / `Audio: WebRTC · via TURN (udp)` / `Audio: relay`), `ios/Tether/Audio/CallAudio.swift` (stats fields as Task 3), localization files.
- Test: `ios/TetherTests/` only if a pure piece is factored out of TetherCore-independent app code; the state machine itself is tested in Task 1 (`RtcHealth`, `RtcRetry`).

**Behaviour:** per spec §4 iPhone lifecycle: attempt = fetch TURN `role=client` → PC (policy all) + data channel `audio` (unordered, maxRetransmits 0) → offer via `link.send(MsgType.rtc, RtcSignal(...))` → trickle; attempt not healthy within 10 s → close + schedule retry (RtcRetry); healthy then unhealthy ≥ 3 s or ICE failed/closed/channel closed → close + retry; keepalive every 250 ms; `trySendAudio` returns true only when healthy and `sendData` succeeded; incoming DC binary → `cipher.open` → AUDIO → `link.deliverSideAudio(AudioFrame.parse(...))`; stop sends `bye`. Published state for UI: `.off`, `.connecting`, `.webrtc(route: String)`, `.relay`.
- [ ] Gate: TetherCore tests, translations check, iOS app build.

### Task 5: Docs

**Files:** `docs/ARCHITECTURE.md`, `docs/USAGE.md` — short section "Call audio over WebRTC (relay mode)": what it is, fallback, the toggle, the in-call `Audio:` line. No implementation details.
