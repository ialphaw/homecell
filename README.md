<p align="center"><img src="docs/images/homecell-icon.svg" alt="Homecell icon" width="128" height="128"></p>

<h1 align="center">Homecell</h1>

<p align="center"><b>Leave the SIM at home. Take the calls with you.</b><br>
Your Android phone keeps the SIM card at home; your iPhone rings, dials, texts and shows your contacts and history
from anywhere — next to it over Bluetooth, or across the internet.</p>

<p align="center">
  <img alt="Private" src="https://img.shields.io/badge/repo-private-lightgrey">
  <img alt="Android 8+" src="https://img.shields.io/badge/Android-8%2B-3DDC84?logo=android&logoColor=white">
  <img alt="iOS 16+" src="https://img.shields.io/badge/iOS-16%2B-000000?logo=apple&logoColor=white">
  <img alt="Relay: Cloudflare Workers" src="https://img.shields.io/badge/relay-Cloudflare%20Workers-F38020?logo=cloudflare&logoColor=white">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<div dir="rtl" lang="fa">

**فارسی:** هوم‌سل سیم‌کارت را در گوشی اندرویدیِ خانه نگه می‌دارد و تماس‌ها، پیامک‌ها، مخاطبین و تاریخچهٔ تماس را
روی آیفون شما می‌آورد؛ کنار هم از طریق بلوتوث، و دور از خانه از طریق اینترنت.

</div>

---

## Why

Some iPhones can't hold a local SIM: unregistered phones in some countries, travel phones, a second number you don't
want on your main device. Homecell turns a spare Android phone into the SIM holder. It stays at home, plugged in, on
Wi-Fi, as its default phone app. Your iPhone becomes the phone you actually use, with a native-feeling app for calls,
texts, contacts and recents.

## What it does

| | |
| --- | --- |
| **Calls** | Incoming calls ring on the iPhone through iOS's own call system (CallKit): answer, decline, dial, hold, mute, speaker, keypad tones, AirPods and the car. Two-way wideband Opus audio. |
| **Texts** | Every conversation, live new messages, send from either SIM, one-time codes with a Copy button, read state shared with the Android phone. |
| **Contacts & Recents** | Your **iPhone's** contacts are the source of names and photos; Phone-app style Recents with ⓘ details, favourites, swipe and long-press actions. |
| **Phone status** | Battery and signal of each SIM in a small glass pill; remote switches for mobile data, hotspot, network mode, carrier (USSD) codes and "Find phone". |
| **Languages** | English, Persian (right to left) and Turkish. |

## Two ways to connect

```mermaid
flowchart LR
  subgraph HOME["At home"]
    A["Android phone<br/>SIM · default phone app"]
  end
  subgraph CF["Cloudflare (your domain)"]
    R["Relay Worker<br/>Durable Object per pair"]
    T["Cloudflare TURN"]
  end
  I["iPhone<br/>Homecell app"]
  A <-.->|"Bluetooth LE (nearby)"| I
  A <==>|"WebSocket: control + backup audio"| R
  R <==> I
  A <-->|"WebRTC UDP: call audio"| T
  T <--> I
  A -->|"Bark push: ring / text"| P["Bark → APNs"] --> I
```

- **Nearby (Bluetooth):** the original Tether link. Direct, end-to-end encrypted, no server. iOS keeps a Bluetooth
  connection alive in the background, so calls ring and texts arrive with the app closed.
- **Away (internet):** both phones keep an outbound connection to a small **Cloudflare Worker relay** on your own
  domain. The relay only forwards bytes it can't read — every frame is still end-to-end encrypted between the two
  phones with the pairing keys.
  - **Call audio** goes over **WebRTC** (direct when possible, otherwise **Cloudflare TURN**). Every audio frame is
    also sent over the relay, and the receiver keeps whichever copy arrives first, so a stalled path never cuts the
    call. Opus in-band FEC and a jitter buffer cover lost packets.
  - **Waking the iPhone:** a free Apple ID can't use Apple's push service, so incoming calls and texts are announced
    through **[Bark](https://github.com/Finb/Bark)** with encrypted payloads. A call rings like a call for about
    30 seconds; tapping it opens Homecell and iOS's call screen appears as soon as the link is up.

## What's in the repo

| Path | What |
| --- | --- |
| `android/app` | The Android SIM-phone app (Kotlin): telephony, SMS, contacts, the call-audio helper, Bluetooth peripheral, relay + WebRTC client, Bark pushes. |
| `ios/Tether` | The iPhone app (SwiftUI): tabs, call screen, CallKit, contacts from the iPhone, relay + WebRTC. |
| `ios/TetherCore` | Shared Swift library: protocol, crypto, link, audio framing (tested on Linux too). |
| `relay` | The Cloudflare Worker relay (TypeScript, Durable Objects), plus the TURN-credential endpoint. |
| `protocol` | The wire protocol, versioned, with test vectors shared by both platforms. |
| `android/client` | The original Android-to-Android client (unchanged from upstream). |

Internal module and package names (`TetherCore`, `app.tether.*`, `tether://`) are kept from upstream on purpose:
renaming them would break installs, pairings and stored settings for no user-visible gain.

## Setting it up

You need a Mac with Xcode (for the iPhone app), JDK 17 + the Android SDK (for the Android app), a Cloudflare account
with a domain, and Bark on the iPhone.

1. **Relay.** In `relay/`: `npm install`, set your domain in `wrangler.jsonc`, then
   `npx wrangler secret put ENROLL_TOKEN` (any long random string) and deploy with `npx wrangler deploy`.
   For TURN, create a Cloudflare Realtime TURN key and store `TURN_KEY_ID` / `TURN_KEY_TOKEN` as secrets the same way.

   **Self-hosted relay (optional, e.g. where the Cloudflare domain is filtered).** The same protocol also runs on any
   Linux VM reachable by bare IP: `npm run build:node` bundles `relay/dist/relay-node.mjs` (Node 22, no
   `node_modules` needed). Give it a self-signed certificate for the IP, run it with
   `relay/selfhost/homecell-relay.service` (env: `ENROLL_TOKEN`, `TURN_SECRET`, `PUBLIC_HOST`, `TLS_KEY`, `TLS_CERT`,
   `DATA_DIR`) and run coturn with `relay/selfhost/turnserver.conf`. The apps reach it at
   `https://<ip>#sha256=<pin>`, where the pin is the unpadded base64url SHA-256 of the certificate's DER
   (`openssl x509 -in cert.pem -outform der | openssl dgst -sha256 -binary | base64 | tr '+/' '-_' | tr -d '=\n'`);
   both apps trust only that exact certificate. **Iran relay (test)** on both phones moves an existing room there
   without re-pairing (`RelayConfig.TEST_RELAY_URL` / `testRelayBaseURL`).
2. **Android phone.** `cd android && ./gradlew :app:assembleDebug`, install the APK, make Homecell the default phone
   app, grant what it asks, and keep it on Wi-Fi. Under **Relay**, paste the enroll token and tap **Create room**.
3. **iPhone.** `cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig`, fill in your team ID and a unique
   bundle ID, then build and install with Xcode (or `tools/reinstall-ios.sh`). Free Apple IDs re-sign every 7 days;
   SideStore can do that on the phone.
4. **Pair.** On the Android phone show the pairing QR code and scan it with Homecell on the iPhone.
5. **Notifications.** Install Bark, copy its key into Homecell › Link › Relay, set Bark's encryption to
   AES-256-CBC with the key Homecell shows, and send a test push.

## Testing

```bash
cd relay && npx tsc --noEmit && npx vitest run                       # relay
cd android && ./gradlew :app:testDebugUnitTest :app:assembleDebug     # Android
docker run --rm -v "$PWD":/src -w /src swift:6.0 swift test           # shared Swift core (Linux)
cd ios && xcodebuild test -project Tether.xcodeproj -scheme TetherUI \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro'           # iPhone UI tests + screenshot tours
```

The UI test target also contains screenshot and motion tours used to review every screen in light, dark and Persian.

## Limits

- Away from home, calls ring through Bark rather than the real incoming-call screen. That needs Apple's VoIP push,
  which needs a paid Apple developer account.
- Free-account iPhone builds expire after 7 days.
- Call audio on the Android side depends on the phone allowing the shell to capture call audio (Android 11+,
  best on 13+). Tested on a Samsung Galaxy A52 and an iPhone 18 Pro.
- MMS, RCS, group messages and video calls are not supported.
- Use it only with your own phones and SIM cards, and follow your local law.

## Credits

Homecell is a fork of **[Tether](https://github.com/amirwmr/tether)** by The Tether authors, which provides the
Bluetooth link, the protocol, the Android phone app and the original iPhone app. Homecell adds the internet relay,
WebRTC/TURN call audio, Bark notifications and a redesigned iPhone app. Both are MIT licensed; see [LICENSE](LICENSE)
and third-party components in [NOTICE](NOTICE).
