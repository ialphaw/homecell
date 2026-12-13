# Cellular iPhone app: native rebuild (2026-12-13)

User brief: "it's slow, it has obvious bugs, it isn't a pure Apple native app. Make a new UI, change the core if
needed. Make me happy with the result." Controller has full design authority (user: "your choice").

## Measured causes of slowness (current code, e701dbe)
1. `Avatar` decodes a base64 JPEG (`Data(base64Encoded:)` + `UIImage(data:)`) on every body evaluation of every row.
2. `AppModel.conversations` regroups *all* SMS on every access; `unreadTotal` calls it; RootView reads `unreadTotal`
   for the tab badge, MessagesView reads `conversations` 3+ times per render.
3. `AppModel.data: Snapshot` is one observed property: any write (a status ping with battery/signal every few seconds,
   a draft keystroke, a read mark) invalidates every view that read any part of it.
4. `messages(thread:)` filters and sorts all SMS on every render of an open thread.
5. RootView wraps the TabView in a VStack with banners, which breaks native tab-bar/safe-area behaviour.

## Decisions (binding)
- **Deployment target iOS 26.0** for the app target and tests (user's phone runs iOS 27; free signing). TetherCore
  package stays at iOS 16 (shared SDK).
- **Native Observation**: drop the `Perception` package. `@Perceptible`→`@Observable`, `@PerceptionIgnored`→
  `@ObservationIgnored`, `@Perception.Bindable`→`@Bindable`, `WithPerceptionTracking { X }`→`X`. Remove the package
  from project.yml and project.pbxproj.
- **Fine-grained state**: `data` becomes `@ObservationIgnored`; views read observed slices that are assigned only when
  their value changed (Array `==` is O(1) when storage is shared). Derived values are stored, not computed:
  `conversations`, `unreadTotal`, `missedCount`, `messagesByThread` (sorted), `groupedRecents`. They are rebuilt only
  when their inputs change. Public names stay the same so call sites keep compiling.
- **Image cache**: decoded contact photos are cached by number key (NSCache), never decoded in `body`.
- **Native shell** (iOS 26): `TabView` with the `Tab` API; `.tabBarMinimizeBehavior(.onScrollDown)`;
  `.tabViewBottomAccessory` shows the live call (name, timer, mute, end; tap opens the call screen) and calls whose
  audio is on another device; no VStack around the TabView.
- **Visual language**: pure system components. System List styles, system navigation with large titles, system
  search, Liquid Glass only where Apple uses it (toolbar, tab bar, accessory, floating controls). Accent stays
  `AccentColor` (teal) for links/selection; call actions use system green, destructive system red. No custom
  backgrounds, no custom-drawn chrome, no fixed font sizes outside the keypad/call screen (Dynamic Type everywhere).
- **Screens** follow the matching Apple app: Recents/Contacts/Keypad = Phone app; Messages list and thread = Messages
  app (bubbles with tails, glass input bar, date separators, tapbacks kept); Link = Settings app (a device header,
  then grouped rows that drill into sub-pages).
- **Motion**: system push/sheet transitions only; `.contentTransition(.numericText())` for counters; symbol effects
  on state toggles; sensory feedback on call/send/delete.
- Behaviour, accessibility identifiers used by UI tests, localisation (en/fa/tr) and RTL must be preserved; UI tests
  are updated only where a screen's structure intentionally changed.
