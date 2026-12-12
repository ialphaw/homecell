# iPhone Contacts + Private Bark Pushes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Cellular (iOS) shows this iPhone's contacts everywhere, and the A52's Bark pushes carry no name, number or SMS text.

**Architecture:** Android: `RelayPush` payload builders drop identities. iOS: pure helpers in TetherCore (`PhoneContactID`, `ContactIndex`), a `PhoneContacts` CNContactStore source in the app, `AppModel.contacts` as the active list chosen by a `contactsSource` setting (default iPhone), views switched to it with Apple's contact editor.

**Tech Stack:** Kotlin/JUnit (Android), Swift 6 / SwiftUI / Contacts / ContactsUI, XCTest (TetherCore in Docker `swift:6.0`), Xcode 27.2.

**Spec:** `docs/superpowers/specs/2026-12-12-iphone-contacts-design.md`

## Global Constraints
- Repo root: `/Users/amirabbasvaziri/Development/projects/iphone_fuckup` (branch `relay`). Always use absolute paths.
- Never install anything globally. Android: `source /Users/amirabbasvaziri/Development/projects/iphone_fuckup/.tools/env.sh` before Gradle.
- Setting key `contactsSource`, values `iphone` | `android`, default `iphone` (also when absent).
- Favourites key `iphoneFavourites` (UserDefaults, `[String]` of CNContact identifiers).
- Push titles are exactly `Cellular`; call body `Incoming call` / `Incoming call · <SIM>`; SMS body `New message` / `New message · code <code>`.
- `android` mode must behave exactly as before (upstream behaviour).
- New user-visible iOS strings get entries in `ios/Tether/Resources/fa.lproj/Localizable.strings` and `tr.lproj/Localizable.strings` (en uses the key as text). Lints: `python3 tools/check-translations.py` and `plutil -lint ios/Tether/Resources/*.lproj/Localizable.strings`.
- Implementers never dispatch subagents. Commit with a Conventional Commit message; do not commit `.superpowers/`.

---

### Task 1: Android — Bark payloads without identities

**Files:**
- Modify: `android/app/src/main/java/app/tether/relay/RelayPush.kt`
- Modify: `android/app/src/main/java/app/tether/link/Hub.kt:197`, `:979`
- Modify: `android/app/src/main/java/app/tether/relay/RelayExtension.kt:82`
- Modify: `android/app/src/main/java/app/tether/ui/RelayActivity.kt:223`
- Test: `android/app/src/test/java/app/tether/relay/RelayPushTest.kt`

**Interfaces:**
- Produces: `RelayPush.ring(simLabel: String?): String`, `RelayPush.sms(text: String): String`, `RelayPush.test(body: String): String`. `oneTimeCode`, `deleteFrame`, `frame` unchanged.

- [ ] **Step 1: Write the failing tests.** In `RelayPushTest.kt` replace `includesSmsCodeAndTruncatesLongBodies` and any test calling the old `ring(who, sim)` signature with:

```kotlin
    @Test fun callRingCarriesNoCallerIdentity() {
        val ring = JSONObject(RelayPush.ring(null))
        assertEquals("Cellular", ring.getString("title"))
        assertEquals("Incoming call", ring.getString("body"))
        assertEquals("1", ring.getString("call"))
        assertEquals("Incoming call · SIM 2", JSONObject(RelayPush.ring("SIM 2")).getString("body"))
        assertFalse(ring.toString().contains("+98"))
    }

    @Test fun smsCarriesOnlyTheCodeNeverSenderOrText() {
        val withCode = JSONObject(RelayPush.sms("Your code is 482913. Do not share"))
        assertEquals("Cellular", withCode.getString("title"))
        assertEquals("New message · code 482913", withCode.getString("body"))
        assertEquals("482913", withCode.getString("copy"))
        assertEquals("sms", withCode.getString("group"))
        assertFalse(withCode.toString().contains("Do not share"))

        val plain = JSONObject(RelayPush.sms("salam, kojaii?"))
        assertEquals("New message", plain.getString("body"))
        assertFalse(plain.has("copy"))
        assertFalse(plain.toString().contains("kojaii"))
    }

    @Test fun testPushKeepsItsBodyUnderTheCellularTitle() {
        val t = JSONObject(RelayPush.test("Test from A52"))
        assertEquals("Cellular", t.getString("title"))
        assertEquals("Test from A52", t.getString("body"))
        assertEquals("sms", t.getString("group"))
    }
```

Also fix any other existing test in that file that calls `RelayPush.ring(` or `RelayPush.sms(` with two arguments so it uses the new signatures with the same intent (grep the file).

- [ ] **Step 2: Run to verify RED.** `cd android && ./gradlew --console=plain :app:testDebugUnitTest --tests 'app.tether.relay.RelayPushTest'` → compile failure (signatures).

- [ ] **Step 3: Implement.** In `RelayPush.kt` replace `ring` and `sms` and add `test`; remove `SMS_BODY_LIMIT`:

```kotlin
    /** The Bark call-ring JSON: says only that a call is ringing (no name, no number), plus the SIM on two-SIM phones. */
    fun ring(simLabel: String?): String = JSONObject()
        .put("title", TITLE)
        .put("body", if (simLabel == null) "Incoming call" else "Incoming call · $simLabel")
        .put("call", "1")
        .put("level", "timeSensitive")
        .put("sound", "minuet")
        .put("url", OPEN_URL)
        .put("group", "calls")
        .put("isArchive", "0")
        .toString()

    /** The Bark SMS JSON: "New message", plus a detected one-time code (body and `copy`); never the sender or text. */
    fun sms(text: String): String {
        val code = oneTimeCode(text)
        return JSONObject()
            .put("title", TITLE)
            .put("body", if (code == null) "New message" else "New message · code $code")
            .put("group", "sms")
            .put("url", OPEN_URL)
            .put("level", "timeSensitive")
            .apply { code?.let { put("copy", it) } }
            .toString()
    }

    /** The test push the Relay screens send: its own text under the same title. */
    fun test(body: String): String = JSONObject()
        .put("title", TITLE)
        .put("body", body)
        .put("group", "sms")
        .put("url", OPEN_URL)
        .put("level", "timeSensitive")
        .toString()
```

and add `private const val TITLE = "Cellular"` next to `OPEN_URL`. Update the KDoc of the object if it mentions names.

Callers:
- `Hub.kt:197`: `app.relay.pushLazy(json = { RelayPush.sms(s.body) })`
- `Hub.kt:979`: `json = { RelayPush.ring(relaySimLabel(info)) },`
- `RelayExtension.kt:82`: `RelayPush.test(testPushBody(deviceName())),`
- `RelayActivity.kt:223`: `RelayPush.test(getString(R.string.relay_test_push_body, app.keys.deviceName())),`

If an import of `contacts` in Hub.kt becomes unused only because of this, leave other uses intact (grep first).

- [ ] **Step 4: GREEN.** `./gradlew --console=plain :app:testDebugUnitTest :app:lintDebug :app:assembleDebug` — all relay tests pass; lint shows only the two pre-existing `MissingPermission` errors in `DeviceRepo`/`TestConnectionService` (if lint fails only on those, record it).

- [ ] **Step 5: Commit.** `feat(android): send Bark pushes without caller or message identity`

---

### Task 2: TetherCore — `PhoneContactID` and `ContactIndex`

**Files:**
- Create: `ios/TetherCore/Sources/TetherCore/PhoneContactID.swift`
- Create: `ios/TetherCore/Sources/TetherCore/ContactIndex.swift`
- Create: `ios/TetherCore/Tests/TetherCoreTests/PhoneContactsTests.swift`

**Interfaces:**
- Produces: `PhoneContactID.make(_ identifier: String) -> Int64` (positive, deterministic);
  `ContactIndex.build(_ contacts: [Contact]) -> ContactIndex` with `names: [String: String]`, `photos: [String: String]` keyed by `PhoneNumber.matchKey`.

- [ ] **Step 1: Failing tests** (`PhoneContactsTests.swift`):

```swift
import XCTest
@testable import TetherCore

final class PhoneContactsTests: XCTestCase {
    func testContactIDIsStablePositiveAndDistinct() {
        let a = PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAC:ABPerson")
        XCTAssertEqual(a, PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAC:ABPerson"))
        XCTAssertGreaterThan(a, 0)
        XCTAssertNotEqual(a, PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAD:ABPerson"))
        XCTAssertGreaterThan(PhoneContactID.make(""), 0)
        // FNV-1a 64 of "a" is 0xaf63dc4c8601ec8c; top bit cleared.
        XCTAssertEqual(PhoneContactID.make("a"), Int64(bitPattern: 0xaf63dc4c8601ec8c & 0x7fff_ffff_ffff_ffff))
    }

    func testIndexMapsEveryNumberAndLaterContactWins() {
        let ali = Contact(id: 1, name: "Ali", phones: [Phone(n: "+98 912 111 2233", type: "mobile")], photo: "QUxJ")
        let sara = Contact(id: 2, name: "Sara", phones: [Phone(n: "09121112233", type: "mobile"), Phone(n: "+44 20 7946 0000", type: "work")])
        let idx = ContactIndex.build([ali, sara])
        XCTAssertEqual(idx.names[PhoneNumber.matchKey("+989121112233")], "Sara")
        XCTAssertEqual(idx.names[PhoneNumber.matchKey("+442079460000")], "Sara")
        XCTAssertEqual(idx.photos[PhoneNumber.matchKey("+989121112233")], "QUxJ")   // Sara has no photo: Ali's stays
        XCTAssertTrue(ContactIndex.build([Contact(id: 3, name: "X", phones: [Phone(n: "", type: "mobile")])]).names.isEmpty)
    }
}
```

(`PhoneNumber.matchKey` keeps the last 9 digits, so `+98 912 111 2233` and `09121112233` share a key.)

- [ ] **Step 2: RED.** From repo root (the root `Package.swift` owns these tests): `docker run --rm -v "$PWD":/src -v tether-swift-build:/build -w /src swift:6.0 swift test --build-path /build --filter PhoneContactsTests` → compile failure.

- [ ] **Step 3: Implement.**

```swift
// PhoneContactID.swift
/// A stable, positive id for an iPhone contact (CNContact.identifier → FNV-1a 64, top bit cleared; never 0),
/// so iPhone contacts fit `Contact.id` alongside the Android phone's ids.
public enum PhoneContactID {
    public static func make(_ identifier: String) -> Int64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in identifier.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        let v = Int64(bitPattern: h & 0x7fff_ffff_ffff_ffff)
        return v == 0 ? 1 : v
    }
}
```

```swift
// ContactIndex.swift
/// Names and photos by `PhoneNumber.matchKey`, from a contact list: what Recents, Messages and calls show.
/// A later contact sharing a number replaces an earlier one's name; a photo is replaced only by another photo.
public struct ContactIndex: Sendable, Equatable {
    public var names: [String: String] = [:]
    public var photos: [String: String] = [:]

    public init() {}

    public static func build(_ contacts: [Contact]) -> ContactIndex {
        var idx = ContactIndex()
        for c in contacts {
            for ph in c.phones {
                let k = PhoneNumber.matchKey(ph.n)
                guard !k.isEmpty else { continue }
                idx.names[k] = c.name
                if let photo = c.photo { idx.photos[k] = photo }
            }
        }
        return idx
    }
}
```

- [ ] **Step 4: GREEN.** Full TetherCore suite in Docker (same command without `--filter`) passes; also the macOS typecheck: `cd ios/TetherCore/Sources && swiftc -typecheck -module-name TetherCore -parse-as-library -I COpus/include -Xcc -fmodule-map-file=/tmp/copusmap/module.modulemap TetherCore/*.swift` (create `/tmp/copusmap/module.modulemap` with `module COpus { header "/Users/amirabbasvaziri/Development/projects/iphone_fuckup/ios/TetherCore/Sources/COpus/include/copus_shim.h" export * }` if missing).

- [ ] **Step 5: Commit.** `feat(ios-core): add PhoneContactID and ContactIndex`

---

### Task 3: iOS app — `PhoneContacts` source and `AppModel` routing

**Files:**
- Create: `ios/Tether/Model/PhoneContacts.swift`
- Modify: `ios/Tether/Model/AppModel.swift` (index, contacts, favourites, add/update routing, mirror)
- Modify: `ios/Tether/App/TetherApp.swift` only if a reload hook on becoming active is not reachable from `AppModel.appActive`'s `didSet` (prefer the `didSet`).
- Modify: `ios/Tether.xcodeproj/project.pbxproj`. The project is XcodeGen-generated but `xcodegen` is not installed (and must not be installed). Add the new file by hand following the exact pattern of `ContactsMirror.swift` (its 4 entries: PBXBuildFile, PBXFileReference, group child, Sources build phase), with fresh unique 24-hex-digit ids.

**Interfaces:**
- Consumes: `PhoneContactID.make`, `ContactIndex.build` (Task 2); `ContactImport.phone(_:label:)` (existing, `Model/ContactImport.swift`).
- Produces (used by Task 4):
  - `enum ContactsSource: String { case iphone, android }`; `static let ContactsSource.key = "contactsSource"`.
  - `AppModel.contactsSource: ContactsSource` (get from UserDefaults with default `.iphone`; set persists, rebuilds index, and when set to `.iphone` turns the mirror off via `contactsMirror.turnOff()` if `UserDefaults.standard.bool(forKey: ContactsMirror.enabledKey)` is true, also setting that key false).
  - `AppModel.contacts: [Contact]` — `.iphone`: `phoneContacts.list`; `.android`: `data.contacts`.
  - `AppModel.phoneContactsAccess: PhoneContacts.Access` (`.unknown`, `.granted`, `.denied`) observable for the Contacts tab.
  - `AppModel.requestPhoneContactsAccess()` — asks iOS, then loads.
  - `AppModel.reloadPhoneContacts()` — reload now (also called on `CNContactStoreDidChange` and when `appActive` turns true, only in `.iphone` mode).
  - `AppModel.favourites` — active list filtered by `starred`.
  - `AppModel.setStarred(_ id: Int64, _ on: Bool)` — `.iphone`: toggles the CNContact identifier for that id in `iphoneFavourites` locally (no link needed, no message sent) and rebuilds; `.android`: unchanged.
  - `AppModel.phoneContactIdentifier(for id: Int64) -> String?` — for the Apple editor.
  - `AppModel.useAndroidNames: Bool` — `contactsSource == .android` (views use it for name precedence).

- [ ] **Step 1: `PhoneContacts.swift`** — `@MainActor final class PhoneContacts` holding `list: [Contact]`, `identifiers: [Int64: String]`, `access`. Loading runs `CNContactStore.enumerateContacts` on a background `Task.detached` with keys `CNContactIdentifierKey, CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactThumbnailImageDataKey, CNContactFormatter.descriptorForRequiredKeys(for: .fullName)`; skips contacts with no phone and no e-mail; name = formatter full name, else organization, else first phone; phones via `ContactImport.phone(value.stringValue, label: labeled.label)`; emails as strings; photo = `thumbnailImageData?.base64EncodedString()`; id = `PhoneContactID.make(identifier)`; starred from the favourites set. Sort by `name.localizedStandardCompare`. Access from `CNContactStore.authorizationStatus(for: .contacts)` (`.authorized` and `.limited` → granted; `.denied`, `.restricted` → denied; `.notDetermined` → unknown). Observe `.CNContactStoreDidChange` and call a reload closure. Favourites: `UserDefaults` `iphoneFavourites`.
- [ ] **Step 2: AppModel.** Replace the body of `rebuildIndex()` with: `if !AppModel.runningTests && contactsSource == .android { contactsMirror.contactsChanged(data.contacts) }` then `let idx = ContactIndex.build(contacts); nameIndex = idx.names; photoIndex = idx.photos`. In `.iphone` mode `rebuildIndex` must run after each phone-contacts load. `updateContact`/`addContact` stay as they are (Android path; Task 4 routes iPhone mode to Apple's editor). Line ~1009 missed-call notification: `from: useAndroidNames ? (c.name ?? displayName(c.num)) : displayName(c.num)`. In tests (`AppModel.runningTests`) and demo mode never touch `CNContactStore`: treat the source as `.android`.
- [ ] **Step 3: Build check.** From `ios/`: `xcodebuild -project Tether.xcodeproj -scheme Tether -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath ../.tools/xcode-dd -skipMacroValidation -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO build` → `BUILD SUCCEEDED`, no new warnings in the files you touched (grep the log).
- [ ] **Step 4: Commit.** `feat(ios): read contacts from this iPhone`

---

### Task 4: iOS app — views, Apple editor, setting, localization

**Files:**
- Modify: `ios/Tether/Views/ContactsViews.swift`, `ios/Tether/Views/PhoneViews.swift` (lines ~30, ~113), `ios/Tether/Views/InCallView.swift:96`, `ios/Tether/Views/MessagesViews.swift:1009`, `ios/Tether/Views/LinkViews.swift` (`PhoneLinksSection`), `ios/Tether/Views/ContactImportView.swift:164`
- Create: `ios/Tether/Views/AppleContactEditor.swift` (and add it to the Xcode project exactly as Task 3 did for its new file)
- Modify: `ios/Tether/Resources/fa.lproj/Localizable.strings`, `ios/Tether/Resources/tr.lproj/Localizable.strings`, `ios/Tether/Resources/Info.plist`, `ios/Tether/Resources/{fa,tr}.lproj/InfoPlist.strings`

**Interfaces:** consumes everything Task 3 produces.

- [ ] **Step 1: Use the active list.** Every `model.data.contacts` in views → `model.contacts` (ContactsView list/empty overlay/filter, ContactDetailView live copy, MessagesViews search at ~1009, ContactImportView existing-check stays `model.data.contacts` because it compares with the Android phone).
- [ ] **Step 2: Name precedence.** `PhoneViews.swift:30`: `Text(model.useAndroidNames ? (e.name ?? model.displayName(e.num)) : model.displayName(e.num))`; search at ~113: include `e.name` only when `useAndroidNames`. `InCallView.swift:96`: `Text((model.useAndroidNames ? call.name : nil) ?? model.name(for: call.number) ?? model.formatted(call.number))`.
- [ ] **Step 3: Contacts tab in `.iphone` mode.**
  - Access `.unknown` → call `model.requestPhoneContactsAccess()` on appear; `.denied` → overlay `EmptyStateView("No Access to Contacts", systemImage: "person.crop.circle.badge.xmark", description: Text("Allow Cellular to use your contacts in Settings."))` with an "Open Settings" button (same as `ContactImportView`).
  - `+` menu: only "New contact" (opens Apple's new-contact editor); "Import from iPhone" hidden; the menu is **not** disabled when the link is down.
  - `.refreshable` → `model.reloadPhoneContacts()`.
  - Favourites section header comment: drop "the Android phone's starred contacts" wording when touched.
- [ ] **Step 4: Detail view in `.iphone` mode.** Star button enabled without the link (calls `model.setStarred`); "Edit" opens Apple's editor for `model.phoneContactIdentifier(for: contact.id)`, enabled without the link. Block button unchanged (needs the link). After the editor closes, nothing else needed: the store change reloads.
- [ ] **Step 5: `AppleContactEditor.swift`.** A `UIViewControllerRepresentable` wrapping a `UINavigationController` with `CNContactViewController`: `init(identifier: String?)`; nil → `CNContactViewController(forNewContact: nil)`; else fetch with `CNContactStore().unifiedContact(withIdentifier:keysToFetch: [CNContactViewController.descriptorForRequiredKeys()])`, `CNContactViewController(for:)`, `allowsEditing = true`, `allowsActions = false`; for an existing contact add a "Done" bar button that dismisses. Delegate `contactViewController(_:didCompleteWith:)` dismisses. Present via `.sheet`.
- [ ] **Step 6: Setting.** In `PhoneLinksSection`, add at the top of the section a `Picker("Contacts from", selection:)` with options "This iPhone" (`.iphone`) and "Android phone" (`.android`) bound to `model.contactsSource`; show the "Copy contacts to this iPhone" toggle and its status only when `.android`. Footer: in `.iphone` mode prepend "Cellular shows the contacts on this iPhone; add and edit them here or in the Contacts app." and drop the copy-contacts sentence; in `.android` mode keep the existing footer text unchanged.
- [ ] **Step 7: Localization.** Add fa and tr entries for every new string: "Contacts from", "This iPhone", "Android phone", "Allow Cellular to use your contacts in Settings.", the new footer sentence (as its own key or the full footer key, matching how the file stores keys), and "Done" only if not already present. Run `python3 tools/check-translations.py` and `plutil -lint ios/Tether/Resources/*.lproj/Localizable.strings`.
- [ ] **Step 7b: Permission text.** Replace `NSContactsUsageDescription` in `ios/Tether/Resources/Info.plist` with: `Cellular shows the names and photos of your contacts for calls and messages, and lets you add and edit them. If you choose Android contacts instead, contacts you pick can be copied to your Android phone.` and give matching fa and tr translations in `fa.lproj/InfoPlist.strings` / `tr.lproj/InfoPlist.strings`.
- [ ] **Step 8: Build check** (same xcodebuild command as Task 3) → `BUILD SUCCEEDED`.
- [ ] **Step 9: Commit.** `feat(ios): show iPhone contacts in every view and edit them with Apple's editor`
