# Call audio resilience on mobile networks — design

Status: approved by the user 2026-12-14 ("yes go ahead with the fixes").
Evidence: iPhone journal 2026-12-13/14, four eSIM calls (iPhone on Irancell/MCI eSIM, A52 at home on Wi-Fi):
WebRTC dropped mid-call twice and the call stayed on the relay for the rest of it; relay keep-alive round trip
grew to 5–9 s (TCP head-of-line + kernel send buffer), giving 2.6–3.8 s audio gaps; WebRTC itself lost 4–8 %.

## Goal
A bad moment on the mobile network costs a short gap, never seconds of delay, and never the rest of the call.

## Changes (both platforms, same numbers)
1. **Fast WebRTC recovery.**
   - `RtcRetry.delay(attempt)`: 500, 1000, 2000, then 4000 ms (was 2/4/8/15 s). Retry stays active for the whole call.
   - Unhealthy → tear down after 1500 ms unhealthy (was 3000). Setup must become healthy within 6 s (was 10).
   - Before tearing down on ICE `disconnected`, try one **ICE restart** (`restartIce()` / renegotiate with
     `iceRestart`) and give it 2 s; only then fail the attempt. Signaling for the restart reuses the existing
     sealed offer/answer/candidate RtcSignal messages with the same attempt id.
   - ICE servers already include Cloudflare TURN (UDP/TCP/TLS); keep `iceTransportPolicy = all` so a restart can
     land on TURN-UDP when the direct route died.
2. **The relay never falls behind (sender).** Audio frames sent over the relay WebSocket are dropped instead of
   queued when the socket is backed up: track bytes/frames handed to the socket whose send completion has not
   fired, and also the age of the oldest unacknowledged frame; drop the new frame if in-flight > 3 frames **or**
   the oldest in-flight is older than 200 ms. Control messages are never dropped.
3. **Late audio is discarded (receiver).** A received audio frame (any path) older than the playout point by more
   than 200 ms (by seq: `(latestSeq - seq) * 20 ms > 200`) is dropped and counted, instead of being played late.
   If the existing jitter buffer already does this with a larger window, lower it to 200 ms for relay-transport
   calls only.
4. **Counters.** Call-stats line on both sides adds `rtc_restarts`, `rtc_reconnects`, `relay_dropped_backlog`,
   `rx_dropped_late`.

## Non-goals
QUIC/WebTransport (Cloudflare Workers cannot terminate it); BLE/L2CAP paths (only `transport == relay` changes
except the receiver late-drop, which is harmless everywhere).

## Testing
Unit tests with fake clocks: retry schedule, 1.5 s unhealthy teardown, ICE-restart-then-fail ordering, sender
backlog drop (count and age), receiver late drop. Gates: iOS `TetherCore` swift tests + app build; Android
`:core:test :app:testDebugUnitTest :app:assembleDebug`. Live: one eSIM call reading the new counters.
