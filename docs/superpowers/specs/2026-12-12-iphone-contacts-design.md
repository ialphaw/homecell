# iPhone contacts as Cellular's contact source + private Bark pushes — design

Date: 2026-12-12. Branch `relay` of the Tether fork. Approved in chat by the user ("2 is good, go ahead").

## Goal
When the user opens Cellular (the iOS app) every name and photo comes from **this iPhone's Contacts**, not the
Android phone's. Bark notifications sent by the A52 carry **no name, no number and no SMS text**: a call says only that
someone is calling; an SMS says "New message" plus a detected one-time code when there is one.

## Out of scope
- Recents and SMS history stay the Android phone's (the SIM lives there); only their displayed names change.
- Nothing is written to the Android phone's contacts; nothing syncs iPhone → Android.
- Apple's Phone Favourites are not readable by apps: Cellular keeps its own favourites.

## Behaviour

### Setting
Link tab, contacts group: **Contacts from: This iPhone / Android phone** (`UserDefaults` key
`contactsSource`, values `iphone` | `android`, default `iphone`, also when the key is absent).
`android` is the upstream behaviour, unchanged in every respect.

### `iphone` mode
1. **Access.** Cellular asks for Contacts access (`CNContactStore.requestAccess(for: .contacts)`) the first time the
   iPhone source is needed. Denied/restricted: the Contacts tab shows the existing "No Access to Contacts" state with
   a button to Settings; names fall back to plain numbers. iOS 18 limited access is fine: whatever contacts iOS
   returns are used.
2. **Loading.** All contacts with at least one phone number or e-mail are read (keys: identifier, given/family name,
   organization, phone numbers with labels, e-mails, thumbnail image data). Display name =
   `CNContactFormatter.string(from:style:.fullName)`, else organization, else first phone number.
   Each becomes a `TetherCore.Contact` with:
   - `id` = `PhoneContactID.make(identifier)` (stable, positive Int64, see TetherCore below);
   - `phones` via the existing `ContactImport.phone(_:label:)` label mapping;
   - `photo` = thumbnail JPEG data base64-encoded (same format the views already decode), nil when none;
   - `starred` = identifier is in the local favourites set.
   Sorted like the Android list today: by `name` with `localizedStandardCompare`.
3. **Live updates.** On `CNContactStoreDidChange` and when the app becomes active, reload (off the main thread,
   result applied on main). No polling.
4. **Index.** `nameIndex`/`photoIndex` are built from the active list (iPhone list in this mode). So Recents,
   Messages, the call screen, CallKit's incoming-call name and missed-call/SMS notifications all show iPhone names.
   Android-provided per-entry names (`CallEntry.name`, `CallInfo.name`) are **ignored** in this mode: display uses
   `displayName(number)` (iPhone name, else formatted number). In `android` mode existing precedence is unchanged.
5. **Favourites.** Stored on the iPhone: `UserDefaults` key `iphoneFavourites`, an array of CNContact identifiers.
   Star/unstar toggles that set locally and works with the link down (no message to Android).
6. **Add / edit.** Use Apple's editor: `CNContactViewController(forNewContact:)` for add, and
   `CNContactViewController(for: contact)` with `allowsEditing = true` for an existing contact (re-fetched with
   `CNContactViewController.descriptorForRequiredKeys()`). Saved through iOS; the change notification reloads the list.
   No `contact.add` / `contact.update` / `contact.star` is sent to Android in this mode.
7. **Hidden in this mode:** "Import Contacts" (iPhone → Android copy) and "Copy contacts to this iPhone"
   (the mirror). Entering `iphone` mode while the mirror is on turns the mirror off (its `turnOff()` deletes exactly
   its own copies), so Android contacts don't come back as duplicates in the iPhone address book.
8. **Blocking** still sends to Android (the SIM phone rejects the call); only the names shown are iPhone ones.
9. The Android phone still syncs its contacts to the app as before (protocol unchanged); in `iphone` mode they are
   just not used for display.

### Switching modes
Changing the setting rebuilds the index immediately; switching to `android` shows the last synced Android contacts.

### Bark pushes (Android, `RelayPush`)
- Call ring: `title` = "Cellular", `body` = "Incoming call" (or "Incoming call · <SIM label>" when the phone has two
  SIMs, as today). No caller name or number anywhere in the payload.
- SMS: `title` = "Cellular", `body` = "New message", or "New message · code <code>" when a one-time code is
  detected; `copy` = the code (as today). No sender, no other text.
- Test push (Relay screen / iOS "Test push"): `title` = "Cellular", body = the existing test text.
- Everything else (call delete frames, levels, groups, encryption) unchanged.

## Components
| Unit | Where | Responsibility |
|---|---|---|
| `RelayPush` | Android `relay/RelayPush.kt` | payloads without identities; callers in `Hub.kt`, `RelayExtension.kt`, `RelayActivity.kt` |
| `PhoneContactID` | iOS `TetherCore/PhoneContactID.swift` | identifier → stable positive Int64 (FNV-1a 64, top bit cleared, 0 mapped to 1) |
| `ContactIndex` | iOS `TetherCore/ContactIndex.swift` | `[Contact]` → (names, photos) keyed by `PhoneNumber.matchKey`, moved out of `AppModel.rebuildIndex` |
| `PhoneContacts` | iOS app `Model/PhoneContacts.swift` | CNContactStore access, load, change observation, favourites set |
| `AppModel` | iOS app | `contactsSource`, `contacts` (active list), index from it, star/add/edit routing, mirror off |
| Views | iOS app | use `model.contacts`; Apple editor sheets; setting row; hidden import/mirror; name precedence |

## Testing
- Android: `RelayPushTest` asserts no name/number/text in ring and SMS payloads, code body/copy, test push title.
- TetherCore (Linux Docker): `PhoneContactID` determinism/positivity/distinctness; `ContactIndex` mapping and that a
  later contact with the same number wins as today.
- iOS app: Xcode build for the device, install on the iPhone 18 Pro, user checks Contacts/Recents/Messages names.
