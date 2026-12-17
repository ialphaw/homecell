# The Android client

`android/client` is an app for a **second Android phone** that does what the iPhone app does: it links to the
Android phone that holds the SIM cards (the one running Tether, `android/app`) and shows its calls, texts, contacts
and call history. The SIM phone stays in a bag; you use the other phone.

| | |
| --- | --- |
| Application id | `app.tether.client` (name "Tether Client"); installs next to `app.tether.android` without touching it |
| Android | 10 (API 29) or later: Bluetooth LE central with L2CAP channels (`createInsecureL2capChannel`); GATT pipe as fallback |
| Client kind | `"android"` in `sync` (protocol §5, §5.1) |
| Languages | English and Persian |

## What it does

- **Pairing**: scans the QR code the SIM phone shows (Tether › Pair) with the camera (ZXing), or takes the code
  pasted by hand (`tether1:…`; the QR code holds `tether://pair?c=…` since 1.2, both are read). Same handshake, keys and token as the iPhone (protocol §3).
- **Link**: scans for the service UUID and also tries the address it last reached the phone at, connects, reads the
  PSM, opens an L2CAP channel (6 s, then the GATT pipe), runs the session, and reconnects for ever with the iPhone's
  rules: at once after a failure, a session restarted on a Bluetooth connection that is still up (twice in a row at
  most), a 12 s setup watchdog, a 10 s connect watchdog, a stall check (a record half received for 10 s), back-off only
  when setup keeps failing (at most 30 s), REJECT 2 → retry after a minute, REJECT 4 → after 5 s, REJECT 3 while
  pairing → "code expired". It pings every 25 s; unlike an iPhone app it is never suspended, so 80 s of silence
  (plus a ping and 10 s of grace) ends a dead session. If two established L2CAP sessions lose their streams or
  report a framing error within 15 minutes while the Bluetooth connection remains up, the client tries a session
  over GATT on that connection (#50). The next ordinary setup prefers L2CAP again. A foreground service
  (connected device) keeps it running.
- **Calls** as self-managed Telecom calls: Telecom routes the audio (earpiece, speaker, wired and Bluetooth headsets,
  the car) and shows the calls to Bluetooth devices; the app rings through its own full-screen notification and has
  its own call screen (answer, decline, mute, audio route, hold, keypad, end; screen off at the ear). The rules of the
  iPhone's CallController are ported unchanged (`CallTracker`): ring first, the hang-up guard against late states,
  a dial hung up before the phone reported it is ended as soon as it shows up, a dial the phone never reports fails
  after 30 s, mirrored answers and holds done on the SIM phone, `elsewhere` ends the local call ("answered
  elsewhere") with a **Move here** banner (`call.take`), and local calls end when the link goes.
- **SIM for texts** (Link › Messages, with two SIMs; `model/TextSim.kt`, the iPhone's rules, #97): the SIM a new
  message starts on, *Phone's default* or one SIM. A conversation takes the SIM its other side last wrote to or the one
  picked with its SIM button, whichever came last (`ClientState.textSim`; a live text or one missed while away moves it,
  a first sync's history does not), so a reply goes out on the SIM the text came in on; calls keep `threadSim`, only
  the picked SIM.
- **SIM for calls** (Link › Calls, with two SIMs; `model/CallSim.kt`, the iPhone's rules): *Phone's default* (the
  conversation's SIM, else the SIM phone's default; the default), one SIM, or *Ask every time* (a list of the SIMs by
  name). Contacts, Messages, a conversation's call button and links from other apps follow it; the keypad's per-SIM
  buttons, Recents (the SIM the call used) and a missed call's Call back do not. With *Ask every time* a link from
  another app opens the keypad, and a call started in the Phone app without a SIM account uses the phone's default.
- **Calls in the Phone app** (Link › Calls, "Use the Phone app for calls", on by default): the SIM phone's SIMs become
  calling accounts of this phone (`CAPABILITY_CALL_PROVIDER`, one per SIM on a dual-SIM phone, served by
  `TetherPhoneConnectionService`). The Phone app rings, shows the call, dials out from its keypad, contacts and history,
  and logs the calls. The user turns the accounts on once in the Phone app's calling accounts. Until then, or with the
  switch off, calls use the self-managed account and this app's call screen (`TelecomBridge.accountFor`). Only the
  local Telecom side changes: the messages on the link are the same. Accounts stay registered while the switch is on
  (removing one makes Android forget it was turned on). The call screen can move a call shown there to the Phone app
  (`moveToPhoneApp`: the same call reported again on a Phone-app account, the old connection dropped without a word to
  the SIM phone), and the link log says where each incoming call went.
- **Call audio** both ways: `AudioRecord` (VOICE_COMMUNICATION, with the platform's echo canceller, noise suppressor
  and gain control) → Opus (Concentus, the codec code shared with the SIM phone) → link; link → Opus → the playout
  buffer ported from TetherCore (same numbers, same tests) → `AudioTrack` (voice communication). A local ringback
  plays from the moment the Android phone says the far end rings (`alerting`; 3 s after the dial when it never says)
  until the far end is audible, by the rule of the iPhone's `RingbackGate` (`calls/RingbackGate.kt`, same tests). The microphone is read but not sent until a call is connected (the iPhone's
  rule); a refused microphone permission, a recorder that does not open, or 6 s of exact silence in a connected call (as on the iPhone) show a warning on the
  call screen and the main screen, with a `microphone:` line in the Link log, and the permission is asked for again when
  a call starts. Call statistics go to the Link log at the end of each call.
  The playout matches the iPhone's tuning of 2026-11-23: arrivals stamped off the link, depth from the arrival
  spread around the far clock's drift (first 2 s left out), frames dropped for lateness filled by Opus concealment.
- **Keypad** with DTMF during calls; **Recents** grouped by day (day cards, a count for calls in a row from one number,
  a date bubble while scrolling; `model/RecentsLayout.kt`), with search, delete (one, picked calls or a whole day), clear and a missed-call badge; **Contacts** with
  Favourites (search, add, edit, star, block); **Messages** (a list with unread counts and dividers, and selecting several to mark read, mute, block or delete; conversations under a heading per day, pinned while
  scrolling, each line in its own direction, texts selected to copy, star or delete together (or part of one copied), a Starred messages screen (`ui/StarredActivity.kt`, `model/Starred.kt`), the time beside each text, an "Unread messages" line where it opens; `model/ThreadLayout.kt`; send from either SIM, outbox while out of
  reach, "Not delivered" for a text whose answer was lost, read state both ways, delete, mute, block).
  "Sent" / "Delivered" under texts sent from the client. Chips above the list: automatic categories (Personal, Codes,
  Banking, Other; `model/ChatSort.kt`) and folders of one's own (`ui/FolderActivity.kt`, `ui/ChipsActivity.kt`), kept on
  this phone only. **Scheduled texts**: hold Send (`ui/ScheduleUi.kt`, `ui/ScheduledActivity.kt`, `model/Schedule.kt`);
  the SIM phone keeps them and sends them at their time (`sms.schedule` / `sms.unschedule` / `sms.scheduled`, only to
  SIM phones with `status.tools.schedule`); one that missed its time while the SIM phone was off shows "Not sent".
  Incoming SMS with a recognised verification code offer **Copy code** below the message. Grouped codes and
  codes written with Persian or Arabic-Indic digits are copied as plain digits for pasting into another app.
  If version 1.3.4 crashes while opening a conversation or receiving a text, update Tether Client to a version
  containing the fix for [#79](https://github.com/amirwmr/tether/issues/79).
- **USSD codes** (Keypad › USSD codes, or a code such as *123# sent with a call button): choose the SIM, run the code on
  the SIM phone (`ussd.send` / `ussd.result`), answer a menu (open on the SIM phone: `ussd.reply` / `ussd.cancel`;
  else a new code that carries the choice, *123# then 2 sends *123*2#), and send recent codes again
  (`ui/UssdActivity.kt`, `model/Ussd.kt`). A code dialed in the Phone app with Tether's account opens this screen.
- **Notifications** for texts (with reply and mark-read) and missed calls. When the newest text in a notification
  has a recognised verification code, **Copy code** copies it without opening the conversation. Unlock the phone
  to use the action.
- **Link screen**: the SIM phone's battery (with a low-battery alert: a notification at a chosen level and every 5 % below it, in its own notification category; `model/BatteryAlert.kt`) and signal per SIM, the connected devices, the switches (mobile data,
  data SIM, hotspot, Bluetooth tethering, airplane mode, network mode per SIM, Share VPN), the audio self-test, the
  Link log, **Send a problem report** (one `.txt` file for an issue, numbers and names removed), pairing and unpairing.
- **Updates** (Link › This phone › Check for updates): the same code as the Android app's Settings › Updates (`client/.../update`, a copy of `app/.../update`):
  `Homecell-Client-<version>.apk` from the latest GitHub release, checked against `SHA256SUMS` and the installed app's
  signing key, installed through Android's installer after the user confirms. See
  [Updating the Android apps](INSTALL.md#updating-the-android-apps).
- **tel: links**: `ACTION_DIAL`, `ACTION_VIEW` and `ACTION_CALL` for `tel:` are registered, so tapping a number in
  another app offers "Call with Tether Client" (the keypad, or a call at once for `ACTION_CALL` while linked).
- Numbers are shown with `PhoneNumberUtils.formatNumber` and this phone's country, left-to-right in Persian too.

## Not done (yet)

- No rich text in messages, no contact photos larger than the synced thumbnails, no contact e-mail editing
  (e-mails are kept as synced).
- No video, MMS, RCS or group messages (as on the iPhone).
- A call answered on the SIM phone itself whose audio comes to this client while it is in the background may have a
  silent microphone: Android lets a background app start a microphone service only in some cases. Calls answered on
  this phone (its call screen or notification) are not affected.
- Calls in the Phone app run while Tether Client itself stays in the background (the Phone app's call screen is in
  front). This works on the Samsung phones (One UI 8) it was written on; other makers' Phone apps, and whether they
  let a background app's microphone into such a call, are not checked yet. Turning the switch off brings back this
  app's own call screen. Stars and the recent USSD codes are kept on this phone only.
- The UI is plain Android views built in code, not Material components. Its buttons come from `ui/Buttons.kt`
  (ripples, a 48dp minimum, TalkBack labels; icons in `res/drawable/ic_*.xml`, tinted from the palette).

## Building

```bash
cd android
./gradlew :client:testDebugUnitTest :client:assembleRelease
adb -s <the client phone> install -r client/build/outputs/apk/release/client-release.apk
```

Same JDK, SDK, Maven mirror and optional signing key as the SIM phone's app (see [BUILD.md](BUILD.md)).

## First run

1. Install and open it; allow Nearby devices (Bluetooth), the microphone and notifications.
2. Link › Pair: on the SIM phone open Tether and tap **Pair**, then point the camera at the code.
3. Link › **Allow running in the background** (battery optimisation off), so the link survives Doze.
4. Calls from Recents, Contacts or the Keypad go out through the SIM phone; incoming calls ring here.
5. Open **Link › Test your first call** to check locked-screen ringing and audio in both directions on your pair.
   The client saves the checks you confirm. See [First call](INSTALL.md#6-first-call).

The SIM phone accepts the iPhone and this client at the same time (protocol §5.1). Call audio goes to the device that
answered or dialed; the other one shows the call as "on …" with **Move here**.

## How it is built

| Part | Where |
| --- | --- |
| Session (handshake, sealed records, ping, stall) | `link/CentralSession.kt`, on the shared `android/core` (`CentralHandshake`, `SecureSession`, `RecordReader`) |
| Reconnect rules | `link/LinkPolicy.kt` (`ClientLinkPolicy`, pure, unit-tested) |
| Bluetooth (scan, GATT, L2CAP, GATT pipe) | `link/BleCentral.kt` (one handler thread) |
| Identity (static key, pairing) | `link/Identity.kt` (Android Keystore key on Android 12+, else a software key), `LinkJournal` |
| Synced state (port of the iPhone's AppModel) | `model/ClientState.kt`, routing in `model/ClientCore.kt` |
| Calls | `calls/CallTracker.kt` (port of CallController, pure), `calls/Telecom.kt` (ConnectionService), `calls/CallAudio.kt`, `calls/Playout.kt` |
| UI | `ui/` (tabs, conversation, call screen, pairing scanner, tel: links) |

## Tests

There is no second Android phone or Bluetooth on the build machine, so the client's stack is tested on the JVM
against a fake SIM phone built from the shared core's peripheral handshake (`src/test/.../Harness.kt`): the
protocol vectors, pairing and every REJECT, a full sync in GATT-sized chunks, sending a text (placeholder → real row),
the outbox on reconnect, an incremental sync with deletions from `sync.ids`, ping round trip, a stalled stream, an
incoming call answered here with Opus audio both ways and hung up, an outgoing call, a call answered elsewhere and
moved back, a dropped link ending local calls and `call.list` bringing them back; and the ported rules (playout
buffer, hang-up guard, reconnect policy, search).

What needs a real second phone: Bluetooth itself (scan, L2CAP, the GATT pipe, reconnects through address changes),
Telecom (ringing, Bluetooth headset and car routing), audio quality and echo cancellation, notifications, the camera
scanner, and battery life with the link up.
