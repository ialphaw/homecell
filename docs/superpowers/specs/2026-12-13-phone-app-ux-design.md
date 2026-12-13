# Phone-app style Recents, Contacts and Messages (iOS app)

Goal: the iPhone app's Recents, Contacts and Messages behave like Apple's Phone and Messages apps. Approved in chat on
2026-12-13. Pinned conversations and contact posters are out of scope.

## Recents
- Row: avatar (contact photo or initials, 36 pt), name (red when missed: types 3 and 5), a subtitle with the number's
  contact label (mobile/work/…; nothing for a number that is not a contact) and the SIM name, the time on the right,
  and a trailing ⓘ button.
- Consecutive entries with the same number, the same missed/not-missed kind and the same calendar day are grouped into
  one row whose name carries the count: "Sara Ahmadi (3)". The row's time and SIM are the newest entry's.
- Tap on the row: call back exactly as today (`callBack`: the entry's SIM, else the SIM rule).
- ⓘ opens Number Details for that number (pushed in the Recents navigation stack).
- Swipe and long-press actions stay as they are today; deleting a grouped row deletes every entry in the group.
- Edit (leading toolbar button) puts the list in selection mode: multi-select rows, a Delete action for the selection,
  and Clear (all recents, with today's confirmation) moves into edit mode. Done leaves it.

## Number Details (new, `NumberDetailsView(number:)`)
- Header: large avatar, the contact name (or the formatted number), and the number's label under it when it is a contact.
- An action row of two rounded buttons, Message and Call (call uses the SIM rule like `model.call(_:rememberedFor:)`).
- A section listing every Recents entry for that number (match by `PhoneNumber.matchKey`), newest first: date and time,
  "Incoming Call" / "Outgoing Call" / "Missed Call" / "Declined Call" / "Blocked Call", duration when > 0, SIM name.
- When the number belongs to a contact: "Open Contact" (pushes `ContactDetailView`). Otherwise "Create New Contact"
  (Apple's editor, prefilled with the number) — only when contacts come from this iPhone.
- Block / Unblock this Caller, as on the contact card.

## Contact card (`ContactDetailView`) and choosing a number
- Header: large avatar and name, then an action row of rounded buttons: Message, Call, and Mail when the contact has an
  e-mail (opens `mailto:`).
- Message / Call with one number act at once; with several numbers they show an iOS-style sheet listing each number
  with its label ("mobile  +98 912 …") to pick from.
- Each number is a row: tapping the row calls it; a context menu offers Call, Message, Copy.
- Favourites keep today's behaviour (tap calls the first number, ⓘ opens the card).

## Messages
- Conversation rows stay as they are (already Messages-like).
- In a conversation, tapping the avatar + name in the title opens a sheet: the contact card when the number is a
  contact, otherwise Number Details.

## Shared
- `AppModel.contact(for number: String) -> Contact?`: the contact owning a number (by `PhoneNumber.matchKey`).
- Every new visible string is added to the en, fa and tr `Localizable.strings` files; `tools/check-translations.py` passes.
- Verification: the iOS app builds; the UI tests pass; the screenshot tour (light, dark, Persian) is reviewed by eye.
