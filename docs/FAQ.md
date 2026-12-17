---
title: FAQ
---

# Frequently asked questions

[راهنمای فارسی و پرسش‌های رایج](fa/faq.md) · [Install guide](INSTALL.md)

### How do I download it?

From the [latest release](https://github.com/ialphaw/homecell/releases/latest): `Homecell-Android-….apk` for the Android
phone with the SIMs, `Homecell-…-unsigned.ipa` for the iPhone, `Homecell-Client-….apk` for a second Android phone.
Which one you need: [Install guide, section 2](INSTALL.md#2-download).

### How do I install the .ipa? Do I need a Mac?

No Mac is needed. Sideload the IPA with your own Apple ID using SideStore (a computer once, then refreshes on the
iPhone), AltStore (Mac or Windows) or Sideloadly (Mac or Windows); TrollStore on the iOS versions it supports. Add
the source `https://github.com/ialphaw/homecell/releases/latest/download/altstore.json` in SideStore or AltStore to get
updates. Step by step: [Install the iPhone app](INSTALL.md#4-install-the-iphone-app).

### Why does the iPhone app stop opening after a week?

A free Apple ID signs apps for 7 days. Refresh it in your sideloading tool before then; your data and pairing are
kept. A paid developer account (building it yourself, [BUILD.md](BUILD.md)) signs for a year; TrollStore does not
expire.

### Does it work Android to Android?

Yes. Install `Homecell-Client-….apk` on the second Android phone (Android 10+) and pair it with the SIM phone's QR
code. It has calls with audio, texts, contacts, recents and the Link switches
([ANDROID-CLIENT.md](ANDROID-CLIENT.md)). It is new and so far tested against a simulated phone, not yet on two
real Android phones: reports are welcome.

### Does it work iPhone to iPhone?

No. The phone with the SIM cards must be Android: iOS does not let any app answer or place the iPhone's own calls,
or read and send its texts. The phone in your hand can be an iPhone, an iPad or an Android phone.

### Which Android versions work? Does Android 10 support calls?

| Android | Texts, contacts, call history | Answer / place / end calls from the iPhone | Call audio on the iPhone |
| --- | --- | --- | --- |
| 8 and 9 | yes | yes | no (talk on the Android phone) |
| 10 | yes | yes | no (talk on the Android phone) |
| 11 and 12 | yes | yes | best effort, depends on the phone |
| 13 and later | yes | yes | yes, best support |

Call audio also needs the phone's Android build to let the shell user capture call audio; the self-test in the app
tells you. More: [features by Android version](devices/android-versions.md).

### Can it fully integrate with the iPhone's Phone and Messages apps?

Partly, within what iOS allows any app:

- **Calls** use the iPhone's own call screen (CallKit): lock screen ringing, answering from AirPods or the car,
  Bluetooth headsets. Optionally (Link tab › Numbers in other apps › **Show calls in the Phone app**) Tether calls
  appear in the Phone app's **Recents** and you can call back from there. Tether's own Recents tab always has the
  full history of the Android phone.
- **Messages**: no. iOS has no way for an app to put texts into the Messages app or send SMS through it. Texts are
  in Tether's own Messages tab, with notifications and quick reply.
- **Contacts** are shown in Tether's own Contacts tab; they are not written into the iPhone's Contacts app.
- **Tapping a phone number** elsewhere can open Tether through Shortcuts / Siri ("Call with"), and on iOS 18.2+ with
  a paid developer account Tether can be the default calling app. Details: [USAGE.md](USAGE.md#calling-numbers-from-other-apps).

### Is there a server or an account? Is it safe?

No server and no account. The phones talk only over Bluetooth, end to end encrypted (P-256 key agreement, AES-GCM),
with keys exchanged by the pairing QR code. Your Apple ID is used only by your own sideloading tool, never by
Tether. See [SECURITY.md](https://github.com/amirwmr/tether/blob/main/SECURITY.md).

### Why does the Android app need Wireless debugging?

Bridging call audio and switching mobile data, hotspot, tethering or airplane mode need permissions only Android's
shell user has. Tether pairs with the phone's own Wireless debugging once and starts a small helper on the phone;
nothing leaves the phone. Texts, contacts and call control work without it.

### Does call audio work when the Android phone is not on Wi-Fi?

Yes, once the helper is running, if **USB debugging** is on too (Developer options; no cable needed). Android turns
Wireless debugging off without Wi-Fi, and with USB debugging off it then stops the helper: call audio and the switches
stop until Wi-Fi is back. Help and diagnostics (and a banner on the main screen) offers **Turn on USB debugging** and the iPhone's Link tab says when this
applies. Starting the helper (after a restart) still needs Wi-Fi, or TCP debugging on a phone without Wi-Fi
([SETUP.md](SETUP.md#call-audio-without-wi-fi-keep-usb-debugging-on)). On Samsung phones, pulling out a connected USB
cable also stops the helper (Samsung restarts adb): turn on Wi-Fi for a few seconds afterwards, and the helper runs
again without Wi-Fi. A call that starts without the helper shows "No call audio: turn on Wi-Fi on this phone for a
moment" on the Android phone and on the iPhone.

### Mobile data is on, but the iPhone shows it off

Up to 1.2.5 some dual-SIM phones on custom ROMs (a Poco X3 Pro, #14) switched mobile data correctly but showed the
wrong state. Later versions read the state from the phone service for the data SIM.

### The other side cannot hear me. What do I do?

Check the iPhone's microphone permission for the app (Settings › Privacy & Security › Microphone; since 1.2 the call
screen and the Link tab say when it is refused or silent) and that the call is not muted. The Android phone keeps its
own microphone out of the call automatically and checks that your voice still gets through; if it does not, try
Settings › "This phone's microphone in calls" › **Left on**, and run the self-test during a call. On Qualcomm
phones (Xiaomi, Redmi, Poco, OnePlus and others) **Muted** mutes the microphone only while your voice goes in through
the in-call music route (`telephony_tx`); with the other routes muting it also silenced your voice, so it stays on. If
the other side hears you only while the Android phone is close to you, the iPhone's voice is not reaching the call and
what they hear is the Android phone's own microphone: put it in another room, call again, and send the problem
reports of **both** phones (the iPhone's alone does not say why). The Android phone tries every way into the call by
itself and its link log says which one it used and why. If the far end hears only the Android phone's own microphone and the phone's own log (logcat) says
`unable to find path 'afe-proxy-playback afe-proxy'`, the phone's own audio configuration (seen on a Xiaomi Mi 8 with a custom Android 13) has no way in for the iPhone's voice;
on a phone rooted with Magisk, **Install fix** under Settings › Call audio fix (root) in the Android app opens one (verified on the Mi 8; offered only where nothing reaches the call, never on a Samsung), at your own risk. On such a rooted Qualcomm phone Tether also switches the Android phone's microphones off in its audio chip during calls, so the other side hears only the iPhone (verified on the Mi 8). Where such a phone also has no in-call route for its second SIM (as a OnePlus Nord N100), the fix adds that too. If calls dialed on the iPhone end at once and incoming calls are
silent both ways, iOS restarted its call service under Tether: with versions up to 1.2.4, swipe Tether away in the
app switcher and open it again (1.2.5 and later recover by themselves). Full list: [TROUBLESHOOTING.md](TROUBLESHOOTING.md#the-other-side-cannot-hear-me).

### I hear my own voice on the iPhone. What can I do?

Update the Android app to 1.3.6 or later. On some phones (Galaxy A05s) the call capture records what Tether puts into
the call, so your voice came back to you; the Android phone now finds that echo after a second or two of talking and
turns it down. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#you-hear-your-own-voice-on-the-iphone-or-the-client).

### The other side hears an echo of itself. What can I do?

The Android phone's earpiece still plays the call and its microphone picks it up. Tether keeps the phone's call volume
at its lowest step during a bridged call; on a rooted Qualcomm phone (Magisk, Shell allowed, after you tapped a root
action under Settings › Call audio fix (root)) it switches the earpiece and the microphones off in the audio chip
instead (verified on a Xiaomi Mi 8). On Samsung phones with a Qualcomm chip (Galaxy A73, A52s) 1.3.7 and later
silence the earpiece completely and the default setting mutes their microphone (with the in-call music route these phones use,
Android's microphone mute keeps your voice in the call, checked during the call). With older versions choose **Muted**
under Settings › "This phone's microphone in calls". See
[TROUBLESHOOTING.md](TROUBLESHOOTING.md#the-other-side-hears-an-echo-of-itself).

### How far apart can the phones be?

Bluetooth range: a few metres, through a bag or a pocket. In the next room it may drop.

### How do I send logs with a bug report?

Send a problem report from each app right after the problem (for audio, right after a test call): on the Android
phone, Tether › **Help** › **Send a problem report** › Share; on the iPhone and in Tether Client, **Link › Send a
problem report**. Each is one `.txt` file with the logs, the setup and, on the Android phone, call-audio diagnostics.
Attach the files to an issue at
[github.com/amirwmr/tether/issues](https://github.com/amirwmr/tether/issues/new/choose). Phone numbers, names,
message text, e-mail, addresses and keys are removed; check the file before posting
([what is in it](TROUBLESHOOTING.md#what-to-include-in-a-report)). Older versions: Tether › Help and diagnostics › **Link log**
› **Share** and, on the iPhone, Link › **Link log** › the share button.
