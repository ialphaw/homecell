# Using Tether

Everything happens in the iPhone app; the Android phone can stay in a bag. Both phones keep working on their own:
what you do on the Android phone shows up on the iPhone, and the other way round.

## Calls

- **Incoming calls** ring on the iPhone with the system call screen, also on the lock screen. With two SIMs, the
  SIM's name follows the caller's name ("Sara · Work").
- **Answer, decline, hang up, mute, hold, keypad, speaker** work as in the Phone app. Holding the phone to your ear
  turns the screen off.
- **Headsets and cars**: with a Bluetooth headset, a car kit or a wired headset connected, the Speaker button becomes
  **Audio**: pick iPhone, Speaker or the accessory to move the call there and back. Choices made on the system
  call screen, in Control Center or on the car's screen are followed too, and a car can answer and end calls (they
  are CallKit calls, so CarPlay shows them without anything extra).
- **Dialling**: Keypad, Recents or a contact. With two SIMs the Keypad has a SIM button and Recents calls back on the
  SIM the call used. Everywhere else (Contacts, Favourites, Messages, links, Shortcuts, Siri) **Link › Calls › SIM for
  calls** decides: *Phone's default* (the default: the SIM chosen in your conversation with that number, else the
  Android phone's own default for calls), always one SIM (the Keypad also starts on it), or *Ask every time* (a list of
  the SIMs by name before the call). A SIM taken out of the phone falls back to the phone's default. While the call connects it is silent, as on a real phone, until the other phone rings; then you hear the ringback
  tone from the iPhone until the other side answers (with an Android phone app up to 1.3.4, or where the network's
  progress cannot be read, the tone starts 3 seconds after you dial). When the number is busy or the network
  fails the call, the iPhone plays the busy or failure tone for 3 seconds and shows **Busy** or **Call failed** (with an
  Android phone app newer than 1.2.6); hang up to stop it at once.
- **Call waiting**: a second call rings as usual; answering it holds the first.
- **Move the call here**: a call answered on the Android phone itself shows on the iPhone with *Move here*, which
  moves its audio to the iPhone.
- **Answer buzz**: when the other side picks up a call you placed from the iPhone (or the Android client), the
  device vibrates briefly, as the system Phone app does. It follows the device's haptics / ringer settings.
- **The Android phone's own call screen**: while a call is on the iPhone or another client, the Android phone also
  pops up its call screen. In the app's **Call audio** card, turn off **Show this phone's call screen while a call is
  on the iPhone** to hide it. Calls you answer or dial on the Android phone itself still show their screen, and the
  call notification (with its End button) stays, because Android requires it.
- **Audio** is Opus at 16 kHz in both directions. The Link log lists, after each call, frames sent and received,
  gaps concealed and the link's round-trip time.
- **Uplink method** in the Android phone app's **Settings** chooses the first route Tether tries for the client's
  voice in the next bridged call; the other routes are still tried when it fails. **Automatic** (the default) puts
  the route the last call-audio self-test chose first, or keeps Tether's own order.

### Call audio over WebRTC (relay mode)

For calls over the internet relay, WebRTC carries audio over UDP using the best available route, including Cloudflare
TURN. Audio stays end-to-end encrypted with the link's keys; if WebRTC is unavailable, Tether automatically falls
back to relay audio. Bluetooth calls are unchanged. The iPhone toggle is at **Link › Relay › WebRTC call audio**
(on by default). During a call, the status line shows `Audio: WebRTC · …` or `Audio: relay`.

## Calling numbers from other apps

Numbers tapped elsewhere on the iPhone (Safari, Mail, Notes, a contact card, a `tel:` link) can be called through the
Android phone. A link never dials by itself: Tether shows "Call …?" and calls when you tap **Call**; if the Android
phone is not connected it says so and **Show in Keypad** (or Cancel) leaves the number in the Keypad. Service codes
(`*140*1#`) and extensions (`;ext=12`, pauses `p` / `,`) are kept.

| Route | What you do once | Account |
| --- | --- | --- |
| Default calling app (iOS 18.2 or later): every phone number you tap opens Tether | Settings › Apps › Default Apps › Calling › choose Tether (shown under its display name) | Paid developer program only (`com.apple.developer.calling-app`); with a free account the app is not offered there |
| The Phone app's Recents: Tether's calls are listed there as a SIM's calls are; tap one to call back through the Android phone | On by default; Link tab › Numbers in other apps › **Show calls in the Phone app** turns it off | Any |
| Names in the Phone app, Siri and caller ID: the Android phone's contacts copied into a "Tether" group in the iPhone's Contacts and kept up to date (numbers already in your own contacts are left out; switching it off deletes exactly those copies) | Link tab › Numbers in other apps › **Copy contacts to this iPhone** (off by default; asks for Contacts access; Android phone mode only) | Any |
| Shortcuts / Siri: "Call with Tether" | Nothing (the App Shortcut is built in). Siri asks for the number. In a shortcut, pass a number or any text containing one, e.g. *Receive text from Share Sheet → Call a Number*, to call a number selected in any app via Share | Any |
| URL scheme: `tether://dial?number=%2B15550100` (also `tether:call?number=…`, `tether://dial/<number>`) | Use it from Shortcuts (Open URL) or a link; iOS asks "Open in …?" first | Any |

Shortcuts, Siri and the Phone app's Recents dial at once when the Android phone is linked (they are your own taps
in system UI), waiting a few seconds for the link after a cold start; links always ask. Without the paid account
there is no way to put Tether in the button list of the Contacts app or to make plain `tel:` links open it.

## Messages

- All conversations, with new texts arriving live. Long texts, emoji and right-to-left text are shown as in
  Messages; links, phone numbers and one-time codes are recognised (codes get a Copy button in the notification).
- **Send** from either SIM. With two SIMs a conversation starts on the SIM its other side last wrote to, so a reply goes
  out on the SIM the text came in on; the SIM button picks another one, which the conversation remembers until the
  other side writes on a different SIM. A new message starts on **Link › Messages › SIM for texts** (*Phone's default*
  until you pick a SIM). Calls do not follow texts: **SIM for calls** keeps the SIM you picked in the conversation.
  A text that could not be confirmed shows
  *Not Delivered* and is never sent twice by itself.
  For long texts split into several SMS parts, all parts must report success before the text is confirmed sent.
- **Read state** is shared: reading on either phone marks the conversation read on both.
- **Swipe** a conversation to delete, mute (no notifications) or block the sender; swiping it the other way marks it
  read. Deleting removes it from the Android phone too.
- **Edit** (iPhone): *Select Messages* picks several conversations (or all) to mark them read or delete them
  (or swipe down over them with two fingers, as in Apple's Messages);
  *Read All* marks every conversation read (missed calls keep their badge); *Unread* shows only unread ones.
- **Read All in one tap**: while texts are unread, the top of the Messages list shows how many with a **Read All**
  button (iPhone), and Tether Client shows a **Read all** icon beside the search field. Both ask first, then mark every
  conversation read here, on the Android phone and on your other devices.
- **Touch and hold** a message (iPhone): *Select Text* chooses and copies part of it, *Forward* puts it into a new
  text, and *Select* picks several to delete, copy or forward together (deleting removes them from the Android phone
  too).
- **Reactions** (iPhone): SMS has none, so, as iPhones do, a reaction travels as a text such as `Loved “see you”`.
  Tether shows such texts (English wording, `Reacted 🎉 to “…”` too) as a reaction on the quoted bubble. To react,
  double-tap a bubble (or touch and hold it › *React*) and pick one of six; choosing yours again takes it back. A
  confirmation shows that it is sent as a text and about how many SMS it takes (the quotes make it UCS-2, so long or
  Persian messages take several). The other side sees that text, unless their messaging app shows it as a reaction.
  Deleting a message also deletes the reaction texts shown on it.
- Search finds names, numbers and message text.

## Contacts and Recents

- **Contacts from** (Link tab): **This iPhone** (the default) or **Android phone**.
- In **This iPhone** mode, Cellular shows this iPhone's Contacts everywhere: Contacts, Recents, Messages and calls.
  **New contact** and **Edit** open Apple's contact editor and save to this iPhone; favourites are kept on the iPhone.
- In **Android phone** mode, Contacts shows the Android phone's contacts; edits are written there and keep each
  number's account and label. **Import from iPhone** (iPhone, Contacts › **+**) and **Copy contacts to this iPhone**
  apply only in this mode.
- **Import from iPhone** (Android phone mode only): iOS asks what the app may read (all contacts, or on iOS 18 only
  chosen ones; *Choose More Contacts…* adds to them later). Contacts the Android phone does not have yet are listed;
  duplicates (same number, or the same e-mail address when there is no number) are skipped. Names, numbers and e-mail
  addresses are saved on the Android phone as phone contacts (not into a Google account). Google contacts are included
  when the account is added to the iPhone with *Contacts* on (Settings › Apps › Contacts › Contacts Accounts).
- Recents: all calls with the SIM used, search, delete one or all, a *Missed* filter. Missed calls badge the tab and
  the app icon and post a notification, as Phone does. Blocked numbers never count.
- Blocking a number blocks it on the Android phone (Android's own block list), so it is blocked whichever phone
  you use.

## Phone tools

Link tab › **Phone tools** (shown when the Android phone's Tether supports it):

- **Carrier codes**: type a code such as a balance check (`*123#`) here or on the **Keypad** (the call button sends it
  as a carrier code, not a call), pick the SIM and send. The exchange opens as a conversation: your code, the
  carrier's answer and, when the carrier shows a menu (`1. Balance 2. Packages…`), a field for your choice; **Cancel**
  closes the menu, **Done** closes the sheet (and an open menu with it). 30 s per answer. Only `*` / `#` codes are
  accepted. Carrier codes may cost money.
- **Find phone**: rings the Android phone loudly (alarm volume at maximum, restored afterwards) for up to 30 seconds. It
  stops when you switch it off, tap Stop in its notification or unlock it.
- **Ringer**: Ring, Vibrate or Silent. Silent needs Do Not Disturb access for Tether on the Android phone (Settings ›
  Notifications › Do Not Disturb); without it the iPhone shows the reason.

## Internet sharing

Use the Android phone's mobile data on the iPhone:

- **Wi-Fi hotspot** (Link tab): turn it on, then join it in the iPhone's Settings › Wi-Fi. Fastest.
- **Bluetooth tethering**: turn it on, then on the iPhone pick the Android phone under Settings › Bluetooth (pair
  it once when asked). Slower, but no Wi-Fi needed. While it is on, Tether's own link also uses the classic
  Bluetooth connection, see [TROUBLESHOOTING.md](TROUBLESHOOTING.md#bluetooth-tethering).

## Share VPN

Android does not send hotspot or tethered traffic through a VPN app. *Share VPN* runs a small proxy in Tether that
does: apps on the iPhone that use it go out through the Android phone's VPN.

1. Turn the VPN on in its own app on the Android phone, and the hotspot on.
2. Turn on **Share VPN** in the Link tab.
3. Once, on the iPhone: Settings › Wi-Fi › the hotspot network › Configure Proxy › Automatic, URL as shown under
   Share VPN in the Link tab.

The proxy listens only on the hotspot and tethering interfaces, never on the phone's own Wi-Fi or mobile network.
iOS has no proxy setting for Bluetooth tethering, so Share VPN works with the hotspot.

## Notifications

New texts and missed calls are notified on the iPhone; reply from the notification, copy one-time codes, and mute
conversations you do not want notified. There are two build variants:

| Variant | When | Notifications show |
| --- | --- | --- |
| Communication Notifications | Signed with a paid Apple developer account | The sender's picture, as in Messages |
| Plain | Free Apple account (`tools/reinstall-ios.sh` falls back to it automatically) | The app icon |

## Keep the app running

Leave Tether in the background; do not swipe it away in the app switcher. iOS does not start a swiped-away app
for Bluetooth, so calls and texts stop reaching the iPhone until you open it again (it links within a few seconds
then). Calls still ring on the Android phone meanwhile. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md#after-closing-the-app).

## Both phones in your hand

The Android phone stays a normal phone: you can call and text on it as usual and the iPhone follows. A call
answered on one is ended on the other's screen.

## The Android phone on its own

Tether is the Android phone's default phone app, so with the iPhone away (or not linked) the Android phone does what
a phone app does:

- **Call screen**: Mute, **Keypad** (tones for menus), **Hold** / **Resume**, the call's duration, and the audio
  route: **Speaker** on and off, or with a Bluetooth headset or car connected one button that moves the call between
  the phone, the speaker and Bluetooth. Held to your ear on the earpiece, the screen goes dark.
- **Call waiting**: a second call shows the first beside it, with **Hold and answer** (where the first call can be
  held) or **End and answer**, and **Decline**. With one call on hold, **Swap** switches between the two.
- **Locked phone**: an incoming call opens the call screen over the lock screen; Answer in the call notification
  does too, Decline and End there act without opening anything. On Android 14 and later, the app's setup asks
  for full-screen notifications when Android has not allowed them.
- **Dial pad and recent calls**: **Keypad and recent calls** at the top of the app, or any `tel:` link or other app's
  "dial" button, opens Tether's dial pad, with one **Call** button per SIM on a dual-SIM phone. Tap a recent call to
  put its number in the field; a long press on 1 calls voicemail, on 0 types +. A number Telecom asks a SIM for (a
  call dialed in another app with "ask every time") shows the SIMs on the call screen.
- **Carrier codes** (`*123#`) typed in Tether's dial pad are sent to the carrier and its answer is shown there. Codes
  typed in the phone maker's own dialer are left to the phone's own telephony, which shows their answer itself;
  Tether's call screen no longer opens over it.
- **Missed calls** get a notification with **Call back**; opening the recent calls marks them seen.

A call answered or dialed on the Android phone stays there when the iPhone links during the call; *Move here* on the
iPhone moves it (see [Calls](#calls)). A call whose audio is on the iPhone keeps the plain screen (Speaker, End), with
the device it is on.
