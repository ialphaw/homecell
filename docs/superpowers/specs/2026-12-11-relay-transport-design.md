# Relay transport: Tether over the internet

Status: approved in brainstorm 2026-12-11. Fork of amirwmr/tether 1.3.8 (`upstream` remote), branch `relay`.

## Goal

The Samsung Galaxy A52 (Android 14, One UI 6.1) holds the SIM and stays at home on Wi-Fi. The iPhone 18 Pro (no
cellular service; internet through a roaming eSIM or any Wi-Fi) gets the A52's calls (both directions, with audio),
texts, contacts and call history over the internet through a relay on Cloudflare. Bluetooth keeps working as today;
using both at once is out of scope for v1.

## Fixed decisions

| Decision | Value |
|---|---|
| Base | Fork of Tether; the end-to-end protocol (handshake, sealed records, messages) is unchanged |
| Relay | Cloudflare Worker + one SQLite-backed Durable Object per pair, Workers Free plan |
| Relay host | `bridge.ialphaw.online` (Worker custom domain on zone `ialphaw.online`); the apex and `www` stay with `ialphaw-resume` |
| iPhone install | Free Apple ID (Xcode free provisioning or SideStore); 7-day re-signing; no APNs/PushKit |
| Waking the iPhone | Bark app (App Store) push, end-to-end encrypted with Bark's AES-256-CBC; tap opens Tether |
| Audio over the relay | Tether's Opus audio records over the same WebSocket (TCP); no WebRTC in v1 |
| Relay storage | Only room id, SHA-256 of the two secrets, creation time. No message queue: Tether's sync-on-connect catches up |

## Components

### 1. Relay (`relay/`, TypeScript, Wrangler)

Routes (all JSON errors as `{"error": "<code>"}`):

| Route | Auth | Effect |
|---|---|---|
| `POST /v1/rooms` body `{room, phoneHash, clientHash}` | `Authorization: Bearer <ENROLL_TOKEN>` (Worker secret) | Creates the room: 201; 409 if it exists; 400 on bad shape; 401 on bad token |
| `GET /v1/rooms/<room>/ws?role=phone\|client` (WebSocket upgrade) | `Authorization: Bearer <secret>`; SHA-256(secret) must equal the stored hash for that role | 101; 401 bad secret; 404 unknown room; 426 not an upgrade |
| anything else | – | 404 |

- `room`: 22-char base64url (16 random bytes). Secrets: 43-char base64url (32 random bytes). Hashes: lowercase hex
  SHA-256 of the secret's UTF-8 text.
- One socket per role. A new socket for a role closes the old one with code 4000 `replaced`.
- **Binary frames** are Tether's byte stream: forwarded unchanged to the other role's socket, dropped if absent.
- **Text frames** (JSON, `t` field):
  - relay → both: `{"t":"peer","up":true|false}` on every change of the other side, and once right after connect.
  - client → relay: `{"t":"fg"}` at connect and every 10 s while the iPhone app is in the foreground; `{"t":"bg"}`
    when it enters the background. The relay records `fg=0` on `bg`.
  - phone → relay: `{"t":"push","id":<request id?>,"device":<bark device key>,"ct":<base64>,"iv":<16 chars>,
    "nid":<notification id?>,"delete":true?,"force":bool?}`. `nid` is plaintext and must match
    `^[A-Za-z0-9_-]{1,64}$`. Encrypted pushes require `ct` and `iv`; when `nid` is present, the relay also POSTs
    `id=<nid>`. A delete requires `nid` and POSTs only `id=<nid>&delete=1`; it does not require `ct` or `iv`.
    All fields are form-encoded with a 10 s timeout and sent to
    `${BARK_URL}/<device>`, unless the client sent `fg` in the last 15 s and `force` is not true. It answers
    `{"t":"pushed","id":<echoed if given>,"sent":bool,"status":<Bark http status or 0>,"reason":<string?>}` with
    `reason` = `foreground` (skipped), `bad_request` (malformed push, status 0) or `network` (Bark unreachable or
    timed out, status 0); no `reason` when Bark answered. Answers may arrive out of order; clients match by `id`.
  - frames from a socket that is no longer open (being replaced) are ignored.
  - the literal text `ping` is answered `pong` by the runtime's auto-response (no wake-up, no billing).
- WebSocket Hibernation API (`ctx.acceptWebSocket`, tags `phone` / `client`); `fg` time kept in the client socket's
  attachment.
- `BARK_URL` defaults to `https://api.day.app`.

### 2. Android phone app (`android/app`)

- **Relay settings** (Settings › Relay): relay URL (default `https://bridge.ialphaw.online`) and the enrollment token,
  entered once. "Create room" generates room + both secrets, calls `POST /v1/rooms`, stores them. Stored in the app's
  private prefs (`relay` file).
- **Pairing QR**: when a room exists, the pairing link gets `&r=<base64url(utf8 "<baseUrl>|<room>|<clientSecret>")>`
  (`baseUrl` like `https://bridge.ialphaw.online`; `http://` only for local tests, mapped to `ws://`).
  The `tether1:` text form is unchanged.
- **RelayClient**: OkHttp WebSocket to `wss://<host>/v1/rooms/<room>/ws?role=phone`, started by `LinkService` while
  a room exists; reconnects with backoff 1, 2, 4 … 60 s; OkHttp protocol pings every 30 s (free at the relay, and they
  detect half-open sockets). On `peer up` it creates a `RelayTransport` (label `relay`, address `relay:<room>`,
  `packets = false`) and calls `hub.onTransport(t)`; on `peer down` or socket loss the transport reports closed.
  If the Hub closes a transport before any peer bytes arrive, the transport is discarded but its WebSocket stays open;
  the next binary frame creates a fresh transport and handshake on that socket. After bytes have arrived, a Hub close
  closes the socket and reconnects at once, so the iPhone sees `peer down`/`peer up` and starts a fresh handshake.
- **Bark config** arrives from the iPhone as extension `x.online.ialphaw.relay` (capability
  `x.online.ialphaw.relay/1`):
  - `x.online.ialphaw.relay.bark` with `id`, body `{device, key}` (key: 32 ASCII chars) → stored; reply `{ok:true}`.
  - `x.online.ialphaw.relay.test` with `id`, body `{}` → sends a forced test push; reply `{sent, status}`.
- **Pushes** (only while a room and Bark config exist; never for test numbers, never for muted threads):
  - incoming call ringing → the encrypted Bark payload has title = caller name or number, body = "Incoming call" +
    SIM label if dual SIM, `call:"1"`, `level:"timeSensitive"`, `sound:"minuet"`, `url:"tether://open"`,
    `group:"calls"`, `isArchive:"0"`. The relay frame carries plaintext `nid:"call-<cid>"`; the encrypted JSON
    contains no `id` or `delete`.
  - that call ends or is answered on any device → a forced delete frame
    `{"t":"push","id":<request id>,"device":<bark device key>,"nid":"call-<cid>","delete":true,"force":true}`.
    A clear is sent only after Bark confirms the corresponding ring push was sent.
  - new SMS → title = sender name or number, body = first 120 chars, `group:"sms"`, `url:"tether://open"`,
    `copy:<one-time code>` when one is detected, `level:"timeSensitive"`.
  - Payload JSON encrypted AES-256-CBC/PKCS7 with the 32-byte ASCII key and a random 16-char alphanumeric IV
    (ASCII bytes), base64 → `ct`.
  - The relay decides foreground suppression; the A52 always asks. A ring is forced only when no UP
    `RelayTransport` connection exists; a clear is always forced.
- Bluetooth wake calls stay as they are for Bluetooth transports; `Hub.wake` on a relay transport is a no-op.
- Settings › Relay shows: room, connected / peer state, last push result, "Test push" (forced).

### 3. iPhone app (`ios/`)

- **PairingCode** parses `r=` into `RelayConfig {baseURL, room, clientSecret}` (optional field; old QR codes have none).
- **TetherLink** gets a relay pipe next to L2CAP/GATT: when a `RelayConfig` is stored, the link runs over a
  `URLSessionWebSocketTask` (`wss://<host>/v1/rooms/<room>/ws?role=client`, `Authorization: Bearer <secret>`) and does
  not scan or connect over Bluetooth. The same handshake, record reader, session, keepalive and delegate paths are
  used; transport name `relay`. On `peer up` the handshake starts; on socket loss or `peer down` the session resets
  and the socket reconnects (backoff 1, 2, 4 … 30 s; at once on `appBecameActive` and on a network path change).
- **Foreground heartbeat**: `{"t":"fg"}` at connect and every 10 s while the app is active; `{"t":"bg"}` when it enters
  the background so the relay stops treating the client as foreground immediately.
- **Settings › Link › Relay** (shown when the pairing code carried a relay; pairing with a code without `r=` returns
  to Bluetooth, so there is no separate on/off in v1): status (relay connected, A52 online), Bark device key field, generated
  32-char encryption key with Copy (the user pastes it into Bark › Encryption › AES-256-CBC), "Send to Android phone"
  (`x.online.ialphaw.relay.bark`), "Test push" (`x.online.ialphaw.relay.test`).
- **`tether://open`** opens the app (already the app's URL scheme); the link connects on activation and the ringing
  call is presented through CallKit by the existing `call.state` path.

## Network changes during a call

The iPhone opens a new socket (Wi-Fi ↔ eSIM), the relay replaces the old one, the A52 sees `peer down`/`peer up`, a new
handshake runs, and Tether's existing rule (a reconnecting client keeps the call audio, PROTOCOL.md §5.1) resumes audio.
Target: audio back within 3 s.

## Security

End-to-end security is Tether's handshake (P-256, AES-256-GCM, keys from the QR). The relay secrets only gate who may
use a room. Push content is encrypted for Bark; the relay and Bark server see the device key, notification id,
ciphertext and timing. The Bark app decrypts notification content. The enrollment token, room secrets and Bark key
never go into logs.

## Out of scope (v1)

Bluetooth and relay at the same time; WebRTC/UDP audio; several clients per room; APNs/PushKit; a VPS deployment
(the relay is plain Workers code; a Node port is a later option); A52 mobile-data fallback.

## Verification

- Relay: unit tests in workerd (`@cloudflare/vitest-pool-workers`), then a live smoke against the deployed Worker:
  room create, two sockets, bytes both ways, `peer` events, replace, push gating with a fake Bark endpoint.
- Android: JVM unit tests for crypto, payloads, QR, relay frame parsing; `RelayTransport` against a local
  WebSocket server; `assembleRelease` builds.
- iOS: TetherCore tests for `PairingCode` `r=` parsing (Linux container); app build in Xcode (needs Xcode installed).
- On devices (owner): pair over the relay, SMS both ways, incoming call via Bark tap → answer, outgoing call, audio
  both ways, Wi-Fi ↔ eSIM switch mid-call.
