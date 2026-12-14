# Call continuity, speaker sync, and connection status

Date: 2026-12-14. Evidence: A52 `link-events.log` and iPhone `link-log.txt` from the eSIM test calls of 2026-12-14 22:13–22:51 (Tehran).

## 1. WebRTC audio survives a relay drop (both apps)

### Evidence
- 22:50:44, 22:50:54, 22:50:54: the relay WebSocket dropped three times in 20 s (eSIM cell/IP change). Each drop closed the
  WebRTC path too: Android `rtc: closed ... reason=link closed` (Hub.onClosed -> closeRtcAudioPath(c, "link closed", terminal = true)),
  iPhone `rtcAudioPath.stop()` when the link state leaves connected (AppModel ~1091-1093). Worst arrival gap 5123 ms.
- 22:14:47 and 22:16:14: the iPhone's relay watchdog opened a fresh relay connection during a call; worst gap 6798 ms; after the
  relink "WebRTC path failed: WebRTC audio did not become healthy within 6 seconds" and the rest of the call ran on the relay.

### Required behaviour
- During a call (a call bridged on Android / a call in `activeCalls` on iPhone) a relay link drop does NOT close the WebRTC
  peer connection or its data channel. Audio frames keep flowing over the data channel in both directions while the relay
  reconnects. The existing grace windows stay (iPhone 8 s, Android 10 s); they end the call only if the relay is not back AND
  WebRTC is not delivering audio.
- When the relay link comes back (a new relay connection from the same peer) the existing WebRTC session is re-attached to it:
  its signalling (rtc messages) goes over the new link; no new offer while the data channel is open and healthy. If the data
  channel died meanwhile, the normal offer/fast-reconnect path runs on the new link.
- Android: the RtcAudioPath and the call audio target are parked on `onClosed` while a call is bridged (instead of terminal close)
  and handed over to the new Connection from the same peer key (like `audio.handOver(old, c)`). The parked path is closed when the
  grace expires or the call ends.
- iPhone: `rtcAudioPath.stop()` is not called on a link drop while calls are active; the call audio keeps its WebRTC sender/receiver.
- The relay watchdog's "relay silent during a call; opening a fresh relay connection" must not stop WebRTC either.
- When the call ends, everything closes as today (bye on both sides).
- Counters: add `rtc_survived_relay_drops` to both apps' call stats lines.

### Tests
Unit tests for the decision logic (keep vs close on link drop with/without a call; re-attach vs re-offer on link back) on both
platforms. Existing tests stay green.

## 2. Speaker stays on (iPhone) - DONE by the controller
Setting the session category mid-call dropped the speaker override (`audio route receiver ..., reason category` 6-9 s after the
user chose speaker), so the Dynamic Island showed no speaker. Fixed: WebRTC's audio module is disabled
(`RTCAudioSession.useManualAudio = true`, `isAudioEnabled = false`), and a category reset during a call re-applies the speaker.

## 3. Reconnecting state and network quality (iPhone UI)

### Reconnecting
- While a call is up and the link to the Android phone is down (the grace window), the call screen's status line shows
  "Reconnecting…" (with a small spinner) instead of the timer, and the call bar's subtitle shows "Reconnecting…". It returns to the
  timer when the link is back. If the grace expires the call ends as today.
- Outside calls, the status pill already shows Searching/Connecting; keep it, and make sure a relay drop while the app is open
  shows "Connecting…" within 1 s (not stale "Connected").

### Quality bars
- A 4-bar signal glyph (SF Symbol `cellularbars` with variable value 0...1) shows the quality of the iPhone <-> Android link:
  - in the status pill (next to the green dot) when connected;
  - on the call screen next to the SIM tag and in the call bar during a call.
- Quality is a pure function in TetherCore (new type in an existing source file), input: transport (bluetooth/relay), path
  (webrtc/relay), last round trip ms, recent loss fraction, recent worst gap ms; output: 0...4 bars and a label
  (Excellent/Good/Fair/Poor/No connection). Bluetooth link with no loss = 4. Thresholds: RTT <150 & loss <2% = 4; <300 & <5% = 3;
  <600 & <10% = 2; else 1; disconnected = 0. A worst gap > 1500 ms in the last 10 s caps at 2.
- Accessible label: "Connection: Good" etc. Colour: default label colour; Poor tints orange.
- Unit tests for the quality function thresholds.
- Strings in en, fa, tr (`Localizable.strings` files under `ios/Tether/Resources/*.lproj/`); `ios/scripts/` localisation check must pass.

## Constraints
- New Swift files need a pbxproj edit: add code to existing files instead.
- Bundle/package IDs, protocol strings and `tether://` stay unchanged.
- Verification: Android `:app:testDebugUnitTest :app:assembleDebug`; iOS `xcodebuild` build + TetherCore tests + affected UI tests
  (each agent uses its own simulator / DerivedData path).
