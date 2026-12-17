import Foundation
import Observation
@_spi(TetherApp) import TetherCore

struct Conversation: Identifiable, Hashable {
    var id: Int64 { thread }
    let thread: Int64
    let address: String
    let last: Sms
    let unread: Int
}

struct RecentCallsGroup: Identifiable {
    var calls: [CallEntry]
    var id: Int64 { calls[0].id }
    var newest: CallEntry { calls[0] }
    var number: String { newest.num }
    var isMissed: Bool { Self.isMissed(newest.type) }

    static func group(_ entries: [CallEntry]) -> [RecentCallsGroup] {
        var groups: [RecentCallsGroup] = []
        for entry in entries {
            if !groups.isEmpty, groups[groups.count - 1].canAppend(entry) {
                groups[groups.count - 1].calls.append(entry)
            } else {
                groups.append(RecentCallsGroup(calls: [entry]))
            }
        }
        return groups
    }

    private func canAppend(_ entry: CallEntry) -> Bool {
        guard let previous = calls.last else { return false }
        let key = PhoneNumber.matchKey(number)
        guard !key.isEmpty, key == PhoneNumber.matchKey(entry.num),
              Self.isMissed(previous.type) == Self.isMissed(entry.type) else { return false }
        let previousDate = Date(timeIntervalSince1970: Double(previous.date) / 1000)
        let entryDate = Date(timeIntervalSince1970: Double(entry.date) / 1000)
        return Calendar.current.isDate(previousDate, inSameDayAs: entryDate)
    }

    private static func isMissed(_ type: Int) -> Bool { type == 3 || type == 5 }
}

struct SyncBodyV1: Encodable {
    var sms: Int64
    var calls: Int64
    var contacts: String
    var codecs: [String]
    var client: ClientHello
    /// The extensions this app speaks (protocol §7.2); left out when there are none.
    var caps: [String]?
}

/// The link as the extensions see it. AppModel keeps `isUp`, `transport` and `inCall` current (main thread).
final class LinkExtensionPort: ExtensionPort {
    let link: TetherLink
    var isUp = false, transport = "none", inCall = false
    init(link: TetherLink) { self.link = link }
    func send(_ type: String, _ body: any Encodable, expectReply: Bool, re: Int?) -> Int? {
        guard isUp else { return nil }
        return link.send(type, body, expectReply: expectReply, re: re)
    }
}

/// How this client introduces itself to the Android phone (the protocol allows several clients).
enum Platform {
    static let kind = "iphone"
    static let clientName = "iPhone"
}
/// The source of contacts shown by Cellular.
enum ContactsSource: String {
    case iphone, android

    static let key = "contactsSource"
}

/// The app's state and the glue between the BLE link, CallKit, audio and the UI.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    /// Link identity in the Keychain (a throw-away one in demo mode).
    let identity: IdentityStore = AppModel.demoMode || AppModel.runningTests ? MemoryIdentityStore() : KeychainIdentityStore()

    /// The app is the host of the unit tests (TetherTests): no Keychain, no saved data read or written, no
    /// notification permission prompt; the tests drive the model through `received` and `resetForTests`.
    static let runningTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Debug demo mode (-TetherDemo…): made-up data, never connects and never saves, so it cannot touch the
    /// real pairing or the real synced data on a device that is also used for real.
    static let demoMode: Bool = {
        #if DEBUG
        let a = ProcessInfo.processInfo.arguments
        return a.contains("-TetherDemo") || a.contains("-TetherDemoCall")
        #else
        return false
        #endif
    }()
    /// Debug demo with -TetherDemoLinked (the UI tests): the screens act as if paired and linked, so what needs the
    /// Android phone is enabled. Nothing reaches a phone: the real link has no session and drops every send.
    static let demoLinked: Bool = {
        #if DEBUG
        return demoMode && ProcessInfo.processInfo.arguments.contains("-TetherDemoLinked")
        #else
        return false
        #endif
    }()
    private static var initialContactsSource: ContactsSource {
        guard !runningTests && !demoMode else { return .android }
        return ContactsSource(rawValue: UserDefaults.standard.string(forKey: ContactsSource.key) ?? "") ?? .iphone
    }
    private static var initialWebRTCCallAudio: Bool {
        guard !runningTests && !demoMode else { return true }
        return AppPreferences.webrtcCallAudio
    }
    @ObservationIgnored let link: TetherLink
    @ObservationIgnored let routeTest: RouteTestRunner
    @ObservationIgnored lazy var rtcAudioPath = RtcAudioPath(link: link) { [weak self] in self?.identity.relay }
    /// The Android phone's contacts in this iPhone's Contacts (Link › Numbers in other apps; off by default).
    @ObservationIgnored lazy var contactsMirror: ContactsMirror = {
        let m = ContactsMirror()
        m.onStatus = { [weak self] in self?.contactsMirrorStatus = self?.contactsMirror.status }
        return m
    }()
    var contactsMirrorStatus: String?
    @ObservationIgnored private let store = SnapshotStore()
    /// Extensions (protocol §7, docs/EXTENDING.md): registered in `registerExtensions`; messages reach them only from
    /// the fallback of `received`, after every core type.
    @ObservationIgnored let extensions = ExtensionRegistry(log: { LinkJournal.shared.add("ext: \($0)") })
    @ObservationIgnored let extensionPort: LinkExtensionPort
    @ObservationIgnored let echo = EchoExtension()
    @ObservationIgnored let relayExtension = RelayExtension()
    /// Bark setup values are persisted by the identity store; results stay in observable app state for the Link tab.
    var barkDeviceKey = ""
    var barkEncryptionKey = ""
    var relayBarkPending = false
    var relayTestPending = false
    var relayBarkResult: RelayExtension.BarkResult?
    var relayTestResult: RelayExtension.TestPushResult?
    /// The last result of the Debug developer row's echo test (Link tab).
    var extensionLine: String?
    @ObservationIgnored lazy var calls = CallController(model: self)
    @ObservationIgnored lazy var audio = CallAudio(model: self, link: link, rtcAudioPath: rtcAudioPath)

    private(set) var linkState: TetherLink.State = .unpaired
    var relaySocketConnected = false
    @ObservationIgnored private(set) var data: Snapshot {
        didSet { updateObservedSlices(from: oldValue) }
    }
    private(set) var allSms: [Sms] = []
    private(set) var messagesByThread: [Int64: [Sms]] = [:]
    private(set) var conversations: [Conversation] = []
    private(set) var unreadTotal = 0
    private(set) var recents: [CallEntry] = []
    private(set) var groupedRecents: [RecentCallsGroup] = []
    private(set) var missedCount = 0
    private(set) var androidContacts: [Contact] = []
    private(set) var status: StatusBody?
    private(set) var lists = BlockLists()
    private(set) var drafts: [String: String] = [:]
    private(set) var readUpTo: [Int64: Int64] = [:]
    private(set) var storedFirstCallChecks = 0
    private var storedContactsSource: ContactsSource = AppModel.initialContactsSource
    var contactsSource: ContactsSource {
        get { Self.runningTests || Self.demoMode ? .android : storedContactsSource }
        set {
            guard !Self.runningTests && !Self.demoMode else { return }
            storedContactsSource = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: ContactsSource.key)
            if newValue == .iphone { disableContactsMirrorIfNeeded() }
            rebuildIndex()
            if newValue == .iphone { requestPhoneContactsAccess() }
        }
    }
    private var storedUseTestRelay = AppPreferences.useTestRelay
    /// Routes the same paired room through the built-in test relay; the Android phone must switch too.
    var useTestRelay: Bool {
        get { storedUseTestRelay }
        set {
            guard newValue != storedUseTestRelay else { return }
            storedUseTestRelay = newValue
            AppPreferences.useTestRelay = newValue
            link.reconnectRelay("relay server changed")
        }
    }
    private var storedForceTestRelayTurn = AppPreferences.forceTestRelayTurn
    /// Takes effect from the next WebRTC setup, and only while `useTestRelay` is on.
    var forceTestRelayTurn: Bool {
        get { storedForceTestRelayTurn }
        set {
            storedForceTestRelayTurn = newValue
            AppPreferences.forceTestRelayTurn = newValue
        }
    }
    private var storedWebRTCCallAudio = AppModel.initialWebRTCCallAudio
    var webrtcCallAudio: Bool {
        get { Self.runningTests || Self.demoMode ? true : storedWebRTCCallAudio }
        set {
            guard !Self.runningTests && !Self.demoMode else { return }
            storedWebRTCCallAudio = newValue
            AppPreferences.webrtcCallAudio = newValue
            if !newValue { rtcAudioPath.stop() }
        }
    }
    private(set) var phoneContacts = PhoneContacts()
    var contacts: [Contact] { contactsSource == .iphone ? phoneContacts.list : androidContacts }
    var phoneContactsAccess: PhoneContacts.Access {
        Self.runningTests || Self.demoMode ? .unknown : phoneContacts.access
    }
    var useAndroidNames: Bool { contactsSource == .android }
    private var hasLiveStatus = false
    var liveStatus: StatusBody? { hasLiveStatus || Self.demoLinked ? status : nil }
    var firstCallChecks: Int {
        get { storedFirstCallChecks }
        set {
            guard storedFirstCallChecks != newValue else { return }
            storedFirstCallChecks = newValue
            data.firstCallChecks = newValue
            persist()
        }
    }
    var lastError: String?
    /// Short confirmation ("Copied") shown for a moment at the bottom.
    var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    func flash(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { self?.notice = nil }
        }
    }
    var lastSync: Date?
    var selftest: SelftestResult?
    /// Importing iPhone contacts into the Android phone (Contacts › Import from iPhone); nil when none is shown.
    private(set) var contactImport: ContactImportRun?
    @ObservationIgnored private var importTimeout: Task<Void, Never>?
    /// Conversations read while the link was down: thread → newest id read, sent on reconnect.
    @ObservationIgnored private var pendingRead: [Int64: Int64] = [:]
    /// Mobile data / hotspot / Bluetooth tethering on the Android phone; nil until first asked.
    var net: NetState?
    /// The switch that was just flipped and has not been confirmed yet ("data", "hotspot", "bt").
    var netPending: String?
    /// Phone section (Link tab): the last carrier-code answer, whether the Android phone is ringing for "find my phone", errors.
    var ussdResult: UssdResult?
    var ussdPending = false
    /// The carrier-code conversation in the USSD sheet: what was sent and each answer, oldest first.
    var ussdLines: [UssdLine] = []
    /// The carrier's menu is open on the Android phone and waits for a reply (`ussd.result` with `session`).
    var ussdSessionOpen = false
    /// The USSD sheet is shown (from the Keypad or Link › Phone tools).
    var showUssd = false
    var finding = false
    var phoneToolError: String?
    var syncing = false
    var openThread: Int64?
    /// Scene is in the foreground (an open thread in a backgrounded app must still notify).
    var appActive = true {
        didSet {
            if appActive != oldValue {
                AppEvents.shared.add(appActive ? "app active" : "app inactive")
                link.setForeground(appActive)
            }
            if appActive && !oldValue {
                link.appBecameActive()
                reloadPhoneContacts()
            }
        }
    }
    #if DEBUG
    /// Calls the -TetherAutoHangup debug option already scheduled to end.
    @ObservationIgnored var autoHangupArmed = Set<String>()
    #endif
    var activeCalls: [String: CallInfo] = [:] {
        didSet {
            if oldValue.isEmpty && !activeCalls.isEmpty { rtcAudioPath.resetCallStats() }
            if activeCalls.isEmpty {
                relayCallLinkDropped = false
                cancelCallLinkGrace()
                relayCallStallPolicy.reset()
            }
            refreshRelayCallWatchdog()
        }
    }
    /// How long a call stays up here ("Reconnecting…") while the link is down. The Android phone keeps the call and gives
    /// its audio back to this iPhone when it reconnects; 8 s ended calls that came back a second later (2026-12-17: drops
    /// of 4 s, 7.5 s and 9.2 s in one call).
    private static let defaultCallLinkGraceDuration = Duration.seconds(60)
    @ObservationIgnored private var callLinkGraceTask: Task<Void, Never>?
    @ObservationIgnored private var callLinkDroppedAt: UInt64?
    @ObservationIgnored private var relayCallLinkDropped = false
    @ObservationIgnored private var relayCallWatchdog: Task<Void, Never>?
    @ObservationIgnored private var relayCallStallPolicy = RelayCallStallPolicy()
    /// A shorter grace is available to deterministic AppModel tests.
    @ObservationIgnored var callLinkGraceDurationForTests: Duration?
    @ObservationIgnored var relayCallWatchdogProbeForTests: (@MainActor () -> TimeInterval?)?
    @ObservationIgnored var relayCallWatchdogReconnectForTests: (@MainActor (String) -> Void)?
    /// The in-app call screen (CallKit shows system UI only for incoming calls).
    var callScreen: CallScreen? { didSet { if oldValue?.uuid != callScreen?.uuid || oldValue?.state != callScreen?.state || oldValue?.speaker != callScreen?.speaker { calls.updateProximity() } } }
    var showCallScreen = false
    /// Calls whose audio is on another client (protocol §5.1): "On … · Move here".
    var remoteCalls: [CallInfo] = []
    /// Figures from the last call's audio (Link tab).
    var lastAudioStats: CallAudio.Stats?
    /// The current call's last few seconds of audio (CallAudio, once a second): what "Weak connection" is judged on.
    var liveCallAudio: LiveAudioWindow.Snapshot?
    /// A dial placed while the link is down waits for it: the call screen says "Connecting…" (CallController).
    var dialWaitingForLink = false
    /// This iPhone's microphone is refused or delivered only silence in the current / last call (call screen, Link tab).
    var micWarning: MicWarning?
    private var pendingSms: [Int: Sms] = [:]

    private(set) var nameIndex: [String: String] = [:]
    private(set) var photoIndex: [String: String] = [:]

    deinit {
        callLinkGraceTask?.cancel()
        relayCallWatchdog?.cancel()
    }

    private init() {
        data = AppModel.demoMode || AppModel.runningTests ? Snapshot() : store.load()
        link = TetherLink(store: identity, restoreID: "app.tether.central")
        let routeTestRunner = RouteTestRunner(link: link)
        routeTest = routeTestRunner
        link.onRelaySignal = { [weak routeTestRunner] raw in
            DispatchQueue.main.async {
                MainActor.assumeIsolatedCompat { routeTestRunner?.receiveSignal(raw) }
            }
        }
        extensionPort = LinkExtensionPort(link: link)
        link.audioSidePath = rtcAudioPath
        phoneContacts.onReload = { [weak self] in self?.reloadPhoneContacts() }
        phoneContacts.onContactsChanged = { [weak self] in self?.rebuildIndex() }
        if let barkStore = identity as? BarkKeyStorage {
            barkDeviceKey = barkStore.barkDeviceKey ?? ""
            barkEncryptionKey = barkStore.barkEncryptionKey ?? ""
        }
        link.delegate = LinkBridge.shared
        link.setForeground(appActive)
        link.log = { msg in NSLog("[link] %@", msg); LinkJournal.shared.add(msg) }
        if contactsSource == .iphone { disableContactsMirrorIfNeeded() }
        initializeObservedSlices()
        rebuildIndex()
        registerExtensions()
        if contactsSource == .iphone { requestPhoneContactsAccess() }
        #if DEBUG
        loadDemoIfRequested()
        applyDebugLaunchOptions()
        debugAudioTest()
        #endif
    }

    #if DEBUG
    func injectDemo(sms: [Sms], contacts: [Contact], recents: [CallEntry], status: StatusBody, lists: BlockLists? = nil) {
        data.sms = sms; data.contacts = contacts; data.recents = recents; data.lastStatus = status; data.lists = lists
        rebuildIndex()
        if AppModel.demoLinked {
            if ProcessInfo.processInfo.arguments.contains("-TetherDemoSearching") {
                data.lastStatus = nil
                linkState = .searching
            } else {
                linkState = .connected(transport: "l2cap")
            }
        }
    }
    #endif

    /// Add your extension here (one line), see docs/EXTENDING.md.
    private func registerExtensions() {
        relayExtension.onBarkResult = { [weak self] result in
            self?.relayBarkPending = false
            self?.relayBarkResult = result
        }
        relayExtension.onTestPushResult = { [weak self] result in
            self?.relayTestPending = false
            self?.relayTestResult = result
        }
        for e in [echo, relayExtension] as [TetherExtension] {
            do { try extensions.register(e) } catch { NSLog("[ext] not registered: %@", "\(error)") }
        }
        // An extension switched off after repeated failures: the Android phone learns it with a new sync.
        extensions.onCapsChanged = { [weak self] in self?.requestSync() }
        extensions.start()
    }

    /// Debug builds (Link › Developer): one x.tether.echo round trip to the Android phone.
    func echoTest() {
        guard let s = extensions.session(for: echo) else {
            extensionLine = "The Android phone does not speak x.tether.echo (older build, or not linked)"; return
        }
        echo.onResult = { [weak self] r in
            self?.extensionLine = r.error.map { "Refused: \($0)" } ?? "\(r.rttMs) ms round trip, clock offset \(r.offsetMs) ms, via \(r.via)"
        }
        extensionLine = echo.ping(s) == nil ? "Not sent" : "Waiting for the Android phone…"
    }

    func setBarkDeviceKey(_ input: String) {
        barkDeviceKey = input
        if input.isEmpty { (identity as? BarkKeyStorage)?.barkDeviceKey = nil }
        relayBarkResult = nil
    }

    func ensureBarkEncryptionKey() {
        guard barkEncryptionKey.isEmpty,
              let store = identity as? BarkKeyStorage,
              let key = store.getOrCreateBarkEncryptionKey() else { return }
        barkEncryptionKey = key
    }

    func sendBarkConfiguration() {
        guard !relayBarkPending else { return }
        guard linkState.isConnected else {
            relayBarkResult = RelayExtension.BarkResult(ok: false, error: "not_connected")
            return
        }
        guard let device = RelayExtension.deviceKey(from: barkDeviceKey) else {
            relayBarkResult = RelayExtension.BarkResult(ok: false, error: "bad_device")
            return
        }
        guard RelayExtension.isValidEncryptionKey(barkEncryptionKey) else {
            relayBarkResult = RelayExtension.BarkResult(ok: false, error: "bad_key")
            return
        }
        barkDeviceKey = device
        (identity as? BarkKeyStorage)?.barkDeviceKey = device
        guard let session = extensions.session(for: relayExtension) else {
            relayBarkResult = RelayExtension.BarkResult(ok: false, error: "unsupported")
            return
        }
        relayBarkResult = nil
        relayBarkPending = true
        if relayExtension.sendBarkConfiguration(session, device: device, key: barkEncryptionKey) == nil {
            relayBarkPending = false
            relayBarkResult = RelayExtension.BarkResult(ok: false, error: "not_connected")
        }
    }

    func sendTestPush() {
        guard !relayTestPending else { return }
        guard linkState.isConnected else {
            relayTestResult = RelayExtension.TestPushResult(sent: false, status: 0, error: "not_connected")
            return
        }
        guard let session = extensions.session(for: relayExtension) else {
            relayTestResult = RelayExtension.TestPushResult(sent: false, status: 0, error: "unsupported")
            return
        }
        relayTestResult = nil
        relayTestPending = true
        if relayExtension.sendTestPush(session) == nil {
            relayTestPending = false
            relayTestResult = RelayExtension.TestPushResult(sent: false, status: 0, error: "not_connected")
        }
    }

    var isPaired: Bool { identity.peerKey != nil || AppModel.demoLinked }
    var peerName: String { identity.peerName ?? "Android" }

    // MARK: derived data

    private func initializeObservedSlices() {
        allSms = data.sms
        recents = data.recents
        androidContacts = data.contacts
        status = data.lastStatus
        lists = data.lists ?? BlockLists()
        drafts = data.drafts
        readUpTo = data.readUpTo
        storedFirstCallChecks = data.firstCallChecks ?? 0
        messagesByThread = Self.groupedMessages(allSms)
        groupedRecents = RecentCallsGroup.group(recents)
        rebuildConversations()
        rebuildMissedCount()
    }

    private func updateObservedSlices(from oldValue: Snapshot) {
        let smsChanged = data.sms != oldValue.sms
        let readStateChanged = data.readUpTo != oldValue.readUpTo
        let recentsChanged = data.recents != oldValue.recents
        let contactsChanged = data.contacts != oldValue.contacts
        let statusChanged = data.lastStatus != oldValue.lastStatus
        let newLists = data.lists ?? BlockLists()
        let listsChanged = newLists != (oldValue.lists ?? BlockLists())
        let draftsChanged = data.drafts != oldValue.drafts
        let firstCallChecksChanged = data.firstCallChecks != oldValue.firstCallChecks

        if smsChanged {
            allSms = data.sms
            messagesByThread = Self.groupedMessages(allSms)
        }
        if recentsChanged {
            recents = data.recents
            groupedRecents = RecentCallsGroup.group(recents)
        }
        if contactsChanged { androidContacts = data.contacts }
        if statusChanged { status = data.lastStatus }
        if listsChanged { lists = newLists }
        if draftsChanged { drafts = data.drafts }
        if readStateChanged { readUpTo = data.readUpTo }
        if firstCallChecksChanged {
            let checks = data.firstCallChecks ?? 0
            if checks != storedFirstCallChecks { storedFirstCallChecks = checks }
        }

        if smsChanged || readStateChanged { rebuildConversations() }
        if recentsChanged || listsChanged || data.recentsSeenUpTo != oldValue.recentsSeenUpTo {
            rebuildMissedCount()
        }
    }

    private func rebuildConversations() {
        var byThread: [Int64: [Sms]] = [:]
        for message in allSms { byThread[message.thread, default: []].append(message) }
        let updated = byThread.compactMap { thread, messages -> Conversation? in
            guard let last = messages.max(by: { $0.date < $1.date }) else { return nil }
            let seen = readUpTo[thread] ?? 0
            let unread = messages.filter { $0.incoming && !$0.read && $0.id > seen }.count
            return Conversation(thread: thread, address: last.addr, last: last, unread: unread)
        }.sorted { $0.last.date > $1.last.date }
        if conversations != updated { conversations = updated }
        let total = updated.reduce(0) { $0 + $1.unread }
        if unreadTotal != total { unreadTotal = total }
    }

    private func rebuildMissedCount() {
        let seen = data.recentsSeenUpTo ?? (recents.map(\.id).max() ?? 0)
        let count = recents.filter { $0.type == 3 && $0.id > seen && !isBlocked($0.num) }.count
        if missedCount != count { missedCount = count }
    }

    private static func groupedMessages(_ messages: [Sms]) -> [Int64: [Sms]] {
        Dictionary(grouping: messages, by: \.thread).mapValues {
            $0.sorted { ($0.date, $0.id) < ($1.date, $1.id) }
        }
    }

    func messages(thread: Int64) -> [Sms] {
        messagesByThread[thread] ?? []
    }

    func thread(for address: String) -> Int64? {
        let key = PhoneNumber.matchKey(address)
        return allSms.last(where: { PhoneNumber.matchKey($0.addr) == key })?.thread
    }

    func name(for number: String) -> String? { nameIndex[PhoneNumber.matchKey(number)] }
    func photo(for number: String) -> String? { photoIndex[PhoneNumber.matchKey(number)] }
    /// Finds the contact that owns this number, matched by its normalized phone-number key.
    func contact(for number: String) -> Contact? {
        let key = PhoneNumber.matchKey(number)
        guard !key.isEmpty else { return nil }
        return contacts.last { contact in
            contact.phones.contains { PhoneNumber.matchKey($0.n) == key }
        }
    }
    /// A contact's name, else the number in a left-to-right isolate (so "+98…" keeps its plus sign in Persian layout).
    func displayName(_ number: String) -> String { name(for: number) ?? (number.isEmpty ? String(localized: "Unknown") : "\u{2066}\(formatted(number))\u{2069}") }
    /// Country national numbers belong to: the default SIM's (from the Android phone), else this iPhone's region.
    var numberRegion: String? {
        let sim = sims.first(where: { $0.sub == status?.defaultSub && $0.country != nil }) ?? sims.first(where: { $0.country != nil })
        return sim?.country ?? Locale.current.region?.identifier
    }
    /// The number grouped for display ("+98 912 345 6789"); short codes, USSD and names unchanged. Display only.
    func formatted(_ number: String) -> String { PhoneFormat.format(number, region: numberRegion) }

    // MARK: missed calls (the Recents badge, like Phone)

    /// Missed calls newer than the last time Recents was looked at (a call the user declined is not missed;
    /// blocked numbers never count).
    func markRecentsSeen() {
        // Nothing to mark before the first calls arrive (a 0 here would defeat the first-sync marker).
        guard !data.recents.isEmpty else { return }
        let top = data.recents.map(\.id).max() ?? 0
        if (data.recentsSeenUpTo ?? -1) < top { data.recentsSeenUpTo = top; persist(); Notifications.shared.updateBadge(unreadTotal + missedCount) }
    }

    var sims: [SimInfo] { status?.sims ?? [] }

    /// The SIM's own name ("Personal", "Work"), only when there are two SIMs (with one it says nothing).
    func simName(_ sub: Int?) -> String? {
        guard sims.count > 1, let sub, let sim = sims.first(where: { $0.sub == sub }) else { return nil }
        return sim.name.isEmpty ? String(localized: "SIM \(sim.slot + 1)") : sim.name
    }

    func markRead(thread: Int64) {
        let newest = data.sms.filter { $0.thread == thread }.map(\.id).max() ?? 0
        if (data.readUpTo[thread] ?? 0) < newest {
            data.readUpTo[thread] = newest
            // Read here means read everywhere: the Android phone and the other device follow.
            // (Placeholder ids of messages still being sent are negative and never the newest real id.)
            if newest > 0 {
                if linkState.isConnected { send(MsgType.smsRead, SmsRead(thread: thread, upTo: newest)) }
                else { pendingRead[thread] = newest }
            }
            persist()
            Notifications.shared.updateBadge(unreadTotal + missedCount)
        }
    }

    /// Several conversations at once (Read All, or a selection in Messages): each as if it had been opened, and
    /// its delivered notifications go too.
    func markRead(threads: [Int64]) {
        for t in threads {
            markRead(thread: t)
            Notifications.shared.clearSms(thread: t)
        }
    }

    /// Texts only: missed calls keep their own badge.
    func markAllRead() { markRead(threads: conversations.filter { $0.unread > 0 }.map(\.thread)) }

    // MARK: delete, mute, block (the Android phone does it and tells every client)

    var blockLists: BlockLists { lists }
    func isMuted(_ thread: Int64) -> Bool { blockLists.muted.contains(thread) }
    func isBlocked(_ number: String) -> Bool { blockLists.isBlocked(number) }

    private func requireLink() -> Bool {
        if linkState.isConnected { return true }
        lastError = String(localized: "The Android phone is not connected.")
        return false
    }

    func deleteConversation(_ thread: Int64) {
        // A conversation that only exists here (texts still waiting to be sent) needs no phone.
        if thread < 0 || !data.sms.contains(where: { $0.thread == thread && $0.id > 0 }) {
            applyDeleted(ids: [], thread: thread); return
        }
        guard requireLink() else { return }
        send(MsgType.smsDelete, SmsDelete(thread: thread), expectReply: true)
        applyDeleted(ids: [], thread: thread)   // at once; the phone's answer confirms (or the next sync restores)
    }

    /// A selection in Messages: the Android phone takes one sms.delete per conversation.
    func deleteConversations(_ threads: [Int64]) {
        for t in threads { deleteConversation(t) }
    }

    func deleteMessages(_ ids: [Int64]) {
        let real = ids.filter { $0 > 0 }
        if !real.isEmpty {
            guard requireLink() else { return }
            send(MsgType.smsDelete, SmsDelete(ids: real), expectReply: true)
        }
        applyDeleted(ids: ids, thread: nil)
    }

    private func applyDeleted(ids: [Int64], thread: Int64?) {
        let gone = Set(ids)
        data.sms.removeAll { gone.contains($0.id) || (thread != nil && $0.thread == thread) }
        smsIndex = [:]
        if let thread { data.readUpTo[thread] = nil; Notifications.shared.clearSms(thread: thread) }
        if !ids.isEmpty { Notifications.shared.clearSms(ids: ids) }
        persist()
        Notifications.shared.updateBadge(unreadTotal + missedCount)
    }

    func deleteRecents(_ ids: [Int64]) {
        guard !ids.isEmpty, requireLink() else { return }
        send(MsgType.callsDelete, CallsDelete(ids: ids), expectReply: true)
        let gone = Set(ids)
        data.recents.removeAll { gone.contains($0.id) }
        persist()
    }

    func clearRecents() {
        guard requireLink() else { return }
        send(MsgType.callsDelete, CallsDelete(all: true), expectReply: true)
        data.recents = []
        persist()
    }

    func setBlocked(_ number: String, _ on: Bool) {
        guard requireLink() else { return }
        var l = blockLists
        let k = PhoneNumber.matchKey(number)
        l.blocked.removeAll { PhoneNumber.matchKey($0) == k }
        if on { l.blocked.append(number) }
        data.lists = l
        send(MsgType.listsSet, ListsSet(what: "block", num: number, on: on), expectReply: true)
    }

    func setMuted(_ thread: Int64, _ on: Bool) {
        guard requireLink() else { return }
        var l = blockLists
        l.muted.removeAll { $0 == thread }
        if on { l.muted.append(thread); Notifications.shared.clearSms(thread: thread) }
        data.lists = l
        send(MsgType.listsSet, ListsSet(what: "mute", thread: thread, on: on), expectReply: true)
    }

    func draft(for address: String) -> String { drafts[PhoneNumber.matchKey(address)] ?? "" }
    func setDraft(_ text: String, for address: String) {
        data.drafts[PhoneNumber.matchKey(address)] = text.isEmpty ? nil : text
        persist()
    }

    /// The SIM picked with the SIM button in this conversation: its texts take it until the other side writes on
    /// another SIM, and calls to the number with SIM for calls on Phone's default take it as before (see TextSim).
    func setPreferredSim(_ sub: Int?, for address: String) {
        let key = PhoneNumber.matchKey(address)
        guard !key.isEmpty else { return }
        data.threadSim[key] = sub
        var texts = data.textSim ?? [:]
        texts[key] = sub
        data.textSim = texts
        persist()
    }

    private func rebuildIndex() {
        if !AppModel.runningTests && !AppModel.demoMode && contactsSource == .android {
            contactsMirror.contactsChanged(androidContacts)
        }
        let idx = ContactIndex.build(contacts)
        nameIndex = idx.names
        photoIndex = idx.photos
    }

    private func disableContactsMirrorIfNeeded() {
        guard UserDefaults.standard.bool(forKey: ContactsMirror.enabledKey) else { return }
        contactsMirror.turnOff()
        UserDefaults.standard.set(false, forKey: ContactsMirror.enabledKey)
    }

    func requestPhoneContactsAccess() {
        guard !Self.runningTests && !Self.demoMode && contactsSource == .iphone else { return }
        phoneContacts.requestAccess()
    }

    func reloadPhoneContacts() {
        guard !Self.runningTests && !Self.demoMode && contactsSource == .iphone else { return }
        phoneContacts.reload()
    }

    func phoneContactIdentifier(for id: Int64) -> String? {
        guard contactsSource == .iphone else { return nil }
        return phoneContacts.identifiers[id]
    }

    /// Every control message this app sends goes out here (the call controller's too); returns the request id.
    @discardableResult
    func send<B: Encodable>(_ type: String, _ body: B, expectReply: Bool = false) -> Int {
        let id = link.send(type, body, expectReply: expectReply)
        sentForTests?(type, body, expectReply, id)
        return id
    }

    /// Unit tests only: sees each message `send` hands to the link (type, body, expects a reply, request id).
    @ObservationIgnored var sentForTests: ((String, any Encodable, Bool, Int) -> Void)?

    private func persist() { if !AppModel.demoMode && !AppModel.runningTests { store.save(data) } }
    /// Saved at once (the outbox of a text sent from a notification must survive the app being suspended).
    func persistNow() { if !AppModel.demoMode && !AppModel.runningTests { store.saveNow(data) } }

    /// Unit tests only: start from the given snapshot with no sync in progress.
    func resetForTests(_ snapshot: Snapshot = Snapshot()) {
        precondition(AppModel.runningTests)
        let hadCallGrace = callLinkGraceTask != nil
        cancelCallLinkGrace()
        relayCallWatchdog?.cancel(); relayCallWatchdog = nil
        callLinkGraceDurationForTests = nil
        relayCallWatchdogProbeForTests = nil
        relayCallWatchdogReconnectForTests = nil
        rtcAudioPath.stop()
        rtcAudioPath.resetCallStats()
        relayCallLinkDropped = false
        if linkState.isConnected {
            activeCalls = [:]
            linkChanged(.searching)
        } else if hadCallGrace {
            calls.linkLost()
        }
        linkState = .unpaired; relaySocketConnected = false; hasLiveStatus = false; sentForTests = nil; pendingRead = [:]
        dialWaitingForLink = false; liveCallAudio = nil
        activeCalls = [:]; remoteCalls = []; extensionPort.inCall = false
        data = snapshot
        pendingIds = SyncIds(sms: [], calls: []); incomingContacts = []; contactsPageStart = true
        smsIndex = [:]; pendingSms = [:]; incrementalSync = false
        net = nil; netPending = nil; ussdResult = nil; ussdPending = false; finding = false; phoneToolError = nil
        ussdLines = []; ussdSessionOpen = false; showUssd = false
        lastError = nil; selftest = nil; syncing = false; openThread = nil
        importTimeout?.cancel(); contactImport = nil
        relayCallStallPolicy.reset()
        extensions.linkDown(); extensionPort.isUp = false; extensionLine = nil
        relayBarkPending = false; relayTestPending = false
        relayBarkResult = nil; relayTestResult = nil
        rebuildIndex()
    }

    // MARK: actions

    func pair(_ code: PairingCode) {
        lastError = nil
        data = Snapshot()
        store.wipe()
        rebuildIndex()
        link.pair(with: code)
    }

    func unpair() {
        link.unpair()
        data = Snapshot()
        store.wipe()
        rebuildIndex()
    }

    /// True while an incremental sync runs: new incoming texts in it were missed while out of reach.
    @ObservationIgnored private var incrementalSync = false

    func requestSync(full: Bool = false) {
        guard linkState.isConnected else { return }
        syncing = true
        incrementalSync = !full && !data.sms.isEmpty
        // From the last *completed* sync: a text that came in live during an interrupted sync must not make us
        // skip the rest of it.
        let lastSms = full ? 0 : (data.smsSyncedUpTo ?? (data.sms.map(\.id).max() ?? 0))
        let lastCall = full ? 0 : (data.recents.map(\.id).max() ?? 0)
        send(MsgType.sync, SyncBodyV1(sms: lastSms, calls: lastCall, contacts: full ? "" : data.contactsVersion,
                                           codecs: CallAudio.supportedCodecs,
                                           client: ClientHello(kind: Platform.kind, name: Platform.clientName),
                                           caps: extensions.caps.isEmpty ? nil : extensions.caps))
        // Conversations read while out of reach.
        for (thread, upTo) in pendingRead { send(MsgType.smsRead, SmsRead(thread: thread, upTo: upTo)) }
        pendingRead.removeAll()
        // Once: everything read on this device before read state was shared with the Android phone.
        if !UserDefaults.standard.bool(forKey: "readStateBackfilled") {
            UserDefaults.standard.set(true, forKey: "readStateBackfilled")
            for (thread, upTo) in data.readUpTo where upTo > 0 { send(MsgType.smsRead, SmsRead(thread: thread, upTo: upTo)) }
        }
    }

    /// Texts written while the link is down (e.g. a notification reply right after a background launch).
    /// Texts written while the link is down: kept in the snapshot, so a suspended or killed app still sends them.
    private var outbox: [OutboxItem] {
        get { data.outbox ?? [] }
        set { data.outbox = newValue.isEmpty ? nil : newValue }
    }

    func sendSms(to: String, body: String, sub: Int?) {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.utf8.count <= 12_000 else { lastError = String(localized: "Message too long"); return }
        // Local placeholder until the Android phone's provider row arrives through sms.new. Ids are negative and unique.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let localId = -max(now, (data.sms.map { -$0.id }.max() ?? 0) + 1)
        let thread = thread(for: to) ?? -Int64(abs(PhoneNumber.matchKey(to).hashValue % 1_000_000))
        let placeholder = Sms(id: localId, thread: thread, addr: to, body: text, date: now, box: 4, read: true, sub: sub)
        data.sms.append(placeholder)
        setDraft("", for: to)
        if linkState.isConnected {
            let id = send(MsgType.smsSend, SmsSend(to: to, body: text, sub: sub), expectReply: true)
            pendingSms[id] = placeholder
        } else {
            outbox.append(OutboxItem(to: to, body: text, sub: sub, placeholder: localId))
            persist()
            lastError = String(localized: "Will send when the Android phone is back in reach")
        }
    }

    private func flushOutbox() {
        let items = outbox
        outbox = []
        persist()
        for o in items {
            let id = send(MsgType.smsSend, SmsSend(to: o.to, body: o.body, sub: o.sub), expectReply: true)
            if let p = data.sms.first(where: { $0.id == o.placeholder }) { pendingSms[id] = p }
        }
    }

    /// After a sync: a text still "sending" that nobody is waiting for any more (its answer was lost with the link)
    /// becomes "Not Delivered", so the user can see it and send it again. Never resent automatically: the Android phone may
    /// have sent it, and a resend would reach the recipient twice.
    private func failStalePlaceholders() {
        let waiting = Set(pendingSms.values.map(\.id)).union(outbox.map(\.placeholder))
        let old = Int64(Date().addingTimeInterval(-120).timeIntervalSince1970 * 1000)
        for i in data.sms.indices where data.sms[i].id < 0 && data.sms[i].box == 4 && data.sms[i].date < old && !waiting.contains(data.sms[i].id) {
            data.sms[i].box = 5
            ProblemLog.shared.record(.error, code: "sms.send_failed", message: "text was not delivered after the link dropped")
        }
    }

    func dial(_ number: String, sub: Int?) {
        // A second call never starts by itself from a tap on a contact: the owner chooses (BusyDialQuestion).
        if calls.hasLiveCall {
            Router.shared.busyDial = Router.BusyDial(number: number, sub: sub)
            return
        }
        calls.startOutgoing(number: number, sub: sub)
    }

    /// "End & Call": ends every call, then places [number] once they are gone (or after 6 s, whatever is left).
    func endAllAndDial(_ number: String, sub: Int?) {
        calls.endAll()
        Task { @MainActor [weak self] in
            for _ in 0..<30 {
                guard let self, self.calls.hasLiveCall else { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            self?.calls.startOutgoing(number: number, sub: sub)
        }
    }

    func addContact(name: String, phones: [Phone], emails: [String]) {
        send(MsgType.contactAdd, ContactAdd(name: name, phones: phones, emails: emails), expectReply: true)
    }

    func importContacts(_ contacts: [ImportContact]) {
        guard !contacts.isEmpty, requireLink() else { return }
        contactImport = ContactImportRun(contacts)
        sendNextImport()
    }

    private func sendNextImport() {
        importTimeout?.cancel()
        guard var run = contactImport else { return }
        guard let next = run.takeNext() else {
            requestSync()   // all answered: fetch the Android phone's contacts once
            return
        }
        let id = send(MsgType.contactAdd, ContactAdd(name: next.name, phones: next.phones, emails: next.emails),
                           expectReply: true)
        run.sent(id)
        contactImport = run
        importTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled, self?.contactImport?.waiting == id { self?.stopContactImport() }
        }
    }

    func stopContactImport() {
        guard var run = contactImport, !run.finished else { return }
        importTimeout?.cancel()
        run.stop()
        contactImport = run
        requestSync()
    }

    func dismissContactImport() {
        stopContactImport()
        contactImport = nil
    }

    func updateContact(id: Int64, name: String, phones: [Phone], emails: [String]) {
        // Show the edit at once; the Android phone's answer (and the re-sync it triggers) settles it.
        if let i = data.contacts.firstIndex(where: { $0.id == id }) {
            data.contacts[i].name = name; data.contacts[i].phones = phones; data.contacts[i].emails = emails
            rebuildIndex()
        }
        send(MsgType.contactUpdate, ContactUpdate(id: id, name: name, phones: phones, emails: emails), expectReply: true)
    }

    /// Favourites are stored locally for iPhone contacts and on the Android phone in Android mode.
    func setStarred(_ id: Int64, _ on: Bool) {
        if contactsSource == .iphone {
            phoneContacts.setStarred(id, on)
            return
        }
        guard requireLink() else { return }
        if let i = data.contacts.firstIndex(where: { $0.id == id }) { data.contacts[i].starred = on }
        send(MsgType.contactStar, ContactStar(id: id, on: on), expectReply: true)
    }

    var favourites: [Contact] { contacts.filter(\.starred) }

    /// Chooses which SIM carries mobile data on the Android phone.
    func setDataSim(_ sub: Int) {
        guard linkState.isConnected else { return }
        netPending = "dataSub"
        net?.err = nil
        send(MsgType.netSet, NetSet(what: "dataSub", on: true, sub: sub), expectReply: true)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(35))
            guard let self, self.netPending == "dataSub" else { return }
            self.netPending = nil
            self.net?.err = String(localized: "The Android phone did not answer.")
        }
    }

    /// Preferred network of a SIM slot on the Android phone (5G / 4G / 3G / 2G, "auto connect" like its own menu).
    func setNetworkMode(slot: Int, _ mode: String) {
        guard linkState.isConnected else { return }
        netPending = "rat\(slot)"
        net?.err = nil
        send(MsgType.netSet, NetSet(what: "rat", on: true, slot: slot, mode: mode), expectReply: true)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(35))
            guard let self, self.netPending == "rat\(slot)" else { return }
            self.netPending = nil
            self.net?.err = String(localized: "The Android phone did not answer.")
        }
    }

    func refreshNet() {
        guard linkState.isConnected else { return }
        send(MsgType.netGet, Empty(), expectReply: true)
    }

    func setNet(_ what: String, on: Bool) {
        guard linkState.isConnected else { return }
        netPending = what
        net?.err = nil
        send(MsgType.netSet, NetSet(what: what, on: on), expectReply: true)
        // A lost reply must not leave the switches greyed out for ever.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(35))
            guard let self, self.netPending == what else { return }
            self.netPending = nil
            self.net?.err = String(localized: "The Android phone did not answer.")
        }
    }

    /// Carrier code (balance etc.) on a SIM of the Android phone; the answer arrives as `ussd.result` (up to 30 s).
    func sendUssd(_ code: String, sub: Int?) {
        let code = code.trimmingCharacters(in: .whitespaces)
        guard linkState.isConnected, !ussdPending else { return }
        guard UssdCode.isValid(code) else {
            ussdResult = UssdResult(ok: false, text: nil, err: String(localized: "Not a carrier code (like *123#)"))
            return
        }
        ussdPending = true; ussdResult = nil
        ussdLines.append(UssdLine(fromMe: true, text: code))
        #if DEBUG
        if AppModel.demoLinked { demoUssd(code); return }
        #endif
        send(MsgType.ussdSend, UssdSend(code: code, sub: sub), expectReply: true)
        ussdTimeout()
    }

    /// A carrier code from the Keypad or Phone tools: the USSD sheet opens with a fresh conversation, then it is sent.
    func startUssd(_ code: String, sub: Int?) {
        if ussdSessionOpen { cancelUssd() }
        ussdLines = []; ussdResult = nil
        showUssd = true
        sendUssd(code, sub: sub)
    }

    /// A choice typed into the carrier's open menu (digits, *, #, +; at most 40).
    func replyUssd(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard ussdSessionOpen, !ussdPending, linkState.isConnected, UssdLine.isReply(text) else { return }
        ussdPending = true
        ussdLines.append(UssdLine(fromMe: true, text: text))
        #if DEBUG
        if AppModel.demoLinked { demoUssd(text); return }
        #endif
        send(MsgType.ussdReply, UssdReply(text: text), expectReply: true)
        ussdTimeout()
    }

    /// Closes the carrier's open menu on the Android phone (the sheet's Cancel, or closing the sheet).
    func cancelUssd() {
        if ussdSessionOpen && linkState.isConnected && !AppModel.demoLinked { send(MsgType.ussdCancel, Empty()) }
        ussdSessionOpen = false
    }

    /// The sheet closed: an open menu is closed too, so the Android phone does not keep it waiting.
    func closeUssd() {
        cancelUssd()
        showUssd = false
    }

    private func ussdTimeout() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(40))
            guard let self, self.ussdPending else { return }
            self.receivedUssd(UssdResult(ok: false, text: nil, err: String(localized: "The Android phone did not answer.")))
        }
    }

    /// An answer from the carrier (or the reason there is none): into the conversation, and whether a menu stays open.
    func receivedUssd(_ r: UssdResult) {
        ussdResult = r
        ussdPending = false
        ussdLines.append(UssdLine(fromMe: false, text: r.ok ? (r.text ?? "") : (r.err ?? String(localized: "No answer")), failed: !r.ok))
        ussdSessionOpen = r.ok && r.session == true
    }

    #if DEBUG
    /// Demo mode: a carrier menu without an Android phone (screenshots, UI tests): a code opens a menu, "1" ends it.
    private func demoUssd(_ input: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self else { return }
            if input == "1" {
                self.receivedUssd(UssdResult(ok: true, text: "Your balance is 12.40. Valid until 30 Dec.", session: false))
            } else if UssdCode.isValid(input) {
                self.receivedUssd(UssdResult(ok: true, text: "1. Balance\n2. Internet packages\n3. Offers", session: true))
            } else {
                self.receivedUssd(UssdResult(ok: true, text: "Unknown choice. 1. Balance", session: true))
            }
        }
    }
    #endif

    func setFinding(_ on: Bool) {
        guard linkState.isConnected else { return }
        phoneToolError = nil
        send(MsgType.phoneFind, PhoneFind(on: on), expectReply: true)
    }

    func setRinger(_ mode: String) {
        guard linkState.isConnected else { return }
        phoneToolError = nil
        send(MsgType.ringerSet, RingerSet(mode: mode), expectReply: true)
    }

    /// The Android phone's "mute its own microphone during bridged calls"; shown at once, confirmed by its next status.
    func setPhoneMicMute(_ on: Bool) {
        guard linkState.isConnected, var st = data.lastStatus, st.helper.micMute != nil else { return }
        send(MsgType.audioSet, AudioSet(micMute: on))
        st.helper.micMute = on
        data.lastStatus = st
    }

    /// The Android phone's "its own microphone during bridged calls" ("auto", "mute", "open"; Android builds that report
    /// `helper.mic`); shown at once, confirmed by its next status.
    func setPhoneMic(_ mic: String) {
        guard linkState.isConnected, var st = data.lastStatus, st.helper.mic != nil else { return }
        send(MsgType.audioSet, AudioSet(mic: mic))
        st.helper.mic = mic
        st.helper.micMute = mic == "mute"
        data.lastStatus = st
    }

    func runSelftest() {
        selftest = nil
        send(MsgType.selftest, Empty(), expectReply: true)
    }

    // MARK: link events (main actor)

    func linkChanged(_ s: TetherLink.State) {
        if AppModel.demoLinked { return }   // the demo's link stays up whatever the simulator's Bluetooth says
        let wasConnected = linkState.isConnected
        let previousTransport: String?
        if case .connected(let transport) = linkState { previousTransport = transport }
        else { previousTransport = nil }
        linkState = s
        AppEvents.shared.add("link state: \(s.reportName)")
        if case .connected(let t) = s {
            if t == "relay" { ProblemDiagnosticUploader.shared.uploadIfDue(model: self) }
            let restoringRelayCall = t == "relay" && relayCallLinkDropped && calls.hasCalls
            relayCallLinkDropped = false
            rtcAudioPath.relayDidReconnect()
            extensionPort.transport = t
            if t != "relay" {
                rtcAudioPath.stop()
            } else if restoringRelayCall {
                rtcAudioPath.relayLinkRestored()
            }
        } else {
            let overRelay = previousTransport == "relay" || relayCallLinkDropped
            if RtcRelayContinuityPolicy.linkDropAction(callActive: calls.hasCalls, overRelay: overRelay) == .keepRtc {
                relayCallLinkDropped = true
                rtcAudioPath.relayDidDrop()
            } else {
                relayCallLinkDropped = false
                rtcAudioPath.stop()
            }
        }
        if s.isConnected && !wasConnected {
            cancelCallLinkGrace(reconnected: true)
            // Before the sync: it carries what the extensions speak.
            extensionPort.isUp = true
            extensions.linkUp(extensionPort)
            lastError = nil
            requestSync()
            flushOutbox()
            calls.linkUp()   // a dial placed while the link was down goes out now
            // Paired and linked: ask for the microphone now, not when a call is answered from the lock screen.
            Microphone.askIfNeeded(paired: isPaired, foreground: appActive)
        }
        if !s.isConnected && wasConnected {
            hasLiveStatus = false
            extensionPort.isUp = false
            stopContactImport()
            extensions.linkDown()
            if calls.hasCalls {
                beginCallLinkGrace()
            } else {
                calls.linkLost()
                remoteCalls = []
            }
            // A sync cut off mid-way must start clean next time.
            contactsPageStart = true
            incomingContacts = []
            pendingIds = SyncIds(sms: [], calls: [])
            // Answers to texts in flight are lost with the link: the next sync settles them (the real row replaces
            // a sent placeholder; an unconfirmed one turns Not Delivered after 2 min, never resent).
            pendingSms = [:]
            syncing = false
        }
        refreshRelayCallWatchdog()
    }

    private func beginCallLinkGrace() {
        cancelCallLinkGrace()
        callLinkDroppedAt = DispatchTime.now().uptimeNanoseconds
        let grace = callLinkGraceDurationForTests ?? Self.defaultCallLinkGraceDuration
        LinkJournal.shared.add("link dropped during a call: keeping the call for \(grace.components.seconds) s")
        callLinkGraceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            guard let self else { return }
            while true {
                guard !Task.isCancelled, self.callLinkGraceTask != nil else { return }
                let connected = self.linkState.isConnected
                guard !connected else { return }
                let now = Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
                guard RtcRelayContinuityPolicy.shouldEndCallAfterGrace(
                    linkConnected: connected,
                    nowMilliseconds: now,
                    lastRtcAudioAt: self.rtcAudioPath.lastRtcAudioReceivedAt
                ) else {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    continue
                }
                self.callLinkGraceTask = nil
                self.callLinkDroppedAt = nil
                LinkJournal.shared.add("link not back and WebRTC audio idle for 3 s: ending calls here, and on the Android phone once it is back")
                ProblemLog.shared.record(.error, code: "call.dropped", message: "call ended after a prolonged link loss")
                self.calls.linkGaveUp()
                self.activeCalls = [:]
                self.remoteCalls = []
                return
            }
        }
    }

    private func cancelCallLinkGrace(reconnected: Bool = false) {
        let startedAt = callLinkDroppedAt
        let wasPending = callLinkGraceTask != nil
        callLinkGraceTask?.cancel()
        callLinkGraceTask = nil
        callLinkDroppedAt = nil
        if reconnected, wasPending, let startedAt {
            let elapsedMilliseconds = (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
            LinkJournal.shared.add("link back during a call after \(elapsedMilliseconds) ms: call kept")
        }
    }

    func endCallLocallyDuringLinkGrace(_ cid: String) -> Bool {
        guard callLinkGraceTask != nil else { return false }
        activeCalls[cid] = nil
        return true
    }

    private func refreshRelayCallWatchdog() {
        guard !activeCalls.isEmpty else {
            relayCallWatchdog?.cancel(); relayCallWatchdog = nil
            relayCallStallPolicy.reset()
            return
        }
        guard activeCalls.values.contains(where: { $0.state == "active" }) else {
            relayCallWatchdog?.cancel(); relayCallWatchdog = nil
            return
        }
        guard linkState.isConnected,
              relayCallWatchdogProbeForTests != nil || link.currentTransport == "relay" else {
            relayCallWatchdog?.cancel(); relayCallWatchdog = nil
            return
        }
        guard relayCallWatchdog == nil else { return }
        relayCallWatchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard self.activeCalls.values.contains(where: { $0.state == "active" }),
                      self.linkState.isConnected,
                      self.relayCallWatchdogProbeForTests != nil || self.link.currentTransport == "relay" else { continue }
                let silence: TimeInterval?
                if let probe = self.relayCallWatchdogProbeForTests { silence = probe() }
                else { silence = self.link.relayInboundSilence() }
                let silenceMilliseconds = silence.map { Int64($0 * 1_000) }
                let rtcCarryingAudio: Bool
                if case .webrtc = self.rtcAudioPath.state { rtcCarryingAudio = true }
                else { rtcCarryingAudio = false }
                guard self.relayCallStallPolicy.shouldReconnect(
                    now: Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000),
                    silenceMilliseconds: silenceMilliseconds,
                    rtcCarryingAudio: rtcCarryingAudio
                ), let silenceMilliseconds else { continue }
                LinkJournal.shared.add("call audio: relay silent for \(silenceMilliseconds) ms during a call; opening a fresh relay connection")
                if let reconnect = self.relayCallWatchdogReconnectForTests {
                    reconnect("relay stalled during a call")
                } else {
                    self.link.replaceStalledRelay("relay stalled during a call")
                }
            }
        }
    }

    func linkFailed(_ reason: String) {
        AppEvents.shared.add("link failed: \(reason)")
        lastError = reason
    }

    func received(_ h: MessageHeader, _ payload: Data) {
        do {
            switch h.t {
            case MsgType.status:
                // Kept in memory; saved with the next real change (a full snapshot write per status was wasted).
                data.lastStatus = try Control.body(StatusBody.self, from: payload)
                hasLiveStatus = true
                extensions.peerCaps(data.lastStatus?.caps)   // absent (older Android builds): no extensions
            case MsgType.smsBatch:
                let b = try Control.body(SmsBatch.self, from: payload)
                let recent = Int64(Date().addingTimeInterval(-6 * 3600).timeIntervalSince1970 * 1000)
                merge(sms: b.items, notify: incrementalSync && b.items.contains { $0.incoming && !$0.read && $0.date > recent },
                      remember: incrementalSync)
                if !b.more {
                    syncing = false; lastSync = Date()
                    data.smsSyncedUpTo = data.sms.map(\.id).filter { $0 > 0 }.max()
                    failStalePlaceholders()
                    persist()
                }
            case MsgType.smsRead:
                // Read on the other device (or re-announced): clear the unread marks here too.
                let r = try Control.body(SmsRead.self, from: payload)
                if (data.readUpTo[r.thread] ?? 0) < r.upTo {
                    data.readUpTo[r.thread] = r.upTo
                    persist()
                    Notifications.shared.clearSms(thread: r.thread)
                    Notifications.shared.updateBadge(unreadTotal + missedCount)
                }
            case MsgType.smsUnread:
                // Read on the Android phone itself (or the other device): unread marks and notifications follow.
                let u = try Control.body(SmsUnread.self, from: payload)
                var changed = Set<Int64>()
                for i in data.sms.indices where data.sms[i].incoming && !data.sms[i].read && data.sms[i].id > 0 {
                    if u.isRead(data.sms[i].id) == true { data.sms[i].read = true; changed.insert(data.sms[i].thread) }
                }
                if !changed.isEmpty {
                    for t in changed where !conversations.contains(where: { $0.thread == t && $0.unread > 0 }) { Notifications.shared.clearSms(thread: t) }
                    persist()
                    Notifications.shared.updateBadge(unreadTotal + missedCount)
                }
            case MsgType.smsDeleted:
                let d = try Control.body(SmsDeleted.self, from: payload)
                if d.ok { applyDeleted(ids: d.ids, thread: d.thread) }
                else { lastError = String(localized: "Not deleted") + (d.err.map { ": \($0)" } ?? ""); requestSync(full: true) }
            case MsgType.callsDeleted:
                let d = try Control.body(CallsDeleted.self, from: payload)
                if d.ok {
                    if d.all == true { data.recents = [] } else { let g = Set(d.ids); data.recents.removeAll { g.contains($0.id) } }
                    persist()
                } else {
                    lastError = String(localized: "Not deleted") + (d.err.map { ": \($0)" } ?? "")
                    requestSync(full: true)
                }
            case MsgType.lists:
                let l = try Control.body(BlockLists.self, from: payload)
                if let err = l.err { lastError = err }
                data.lists = l
                for t in l.muted { Notifications.shared.clearSms(thread: t) }
                persist()
            case MsgType.syncIds:
                // Whatever the phone no longer has was deleted there or on the other client.
                let page = try Control.body(SyncIds.self, from: payload)
                pendingIds.sms += page.sms; pendingIds.calls += page.calls
                if page.more == true { break }
                let s = pendingIds
                pendingIds = SyncIds(sms: [], calls: [])
                let before = (data.sms.count, data.recents.count)
                let goneSms = data.sms.filter { $0.id > 0 && !SyncIds.contains(s.sms, $0.id) }.map(\.id)
                data.recents.removeAll { !SyncIds.contains(s.calls, $0.id) }
                if !goneSms.isEmpty { applyDeleted(ids: goneSms, thread: nil) }
                if (data.sms.count, data.recents.count) != before { persist() }
            case MsgType.smsNew:
                let b = try Control.body(SmsNew.self, from: payload)
                merge(sms: [b.item], notify: b.item.incoming, remember: true)
            case MsgType.smsResult:
                let r = try Control.body(SmsResult.self, from: payload)
                if let re = h.re, let p = pendingSms[re] {
                    if let i = data.sms.firstIndex(where: { $0.id == p.id }) { data.sms[i].box = r.ok ? 2 : 5 }
                    if r.state != "sent" { pendingSms[re] = nil }
                    if !r.ok || r.state != "sent" {
                        ProblemLog.shared.record(.error, code: "sms.send_failed", message: "text was not delivered")
                    }
                    if !r.ok { lastError = String(localized: "Message not sent") + (r.err.map { ": \($0)" } ?? "") }
                }
            case MsgType.contactsBatch:
                let b = try Control.body(ContactsBatch.self, from: payload)
                // A full sync arrives in pages; swap the list in once the last page is here.
                if b.full && contactsPageStart { incomingContacts = [] }
                contactsPageStart = !b.more
                incomingContacts += b.items
                if !b.more {
                    data.contacts = incomingContacts.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    data.contactsVersion = b.version
                    incomingContacts = []
                    rebuildIndex()
                    persist()
                }
            case MsgType.contactResult:
                let r = try Control.body(ContactResult.self, from: payload)
                if var run = contactImport, run.answered(h.re, ok: r.ok) {
                    contactImport = run
                    sendNextImport()
                    break
                }
                if !r.ok { lastError = r.err.map { String(localized: "Contact not saved") + ": " + $0 } ?? String(localized: "Contact not saved") }
                // Saved or not, fetch the Android phone's version so both sides agree again.
                requestSync()
            case MsgType.callsBatch:
                let b = try Control.body(CallsBatch.self, from: payload)
                // First sync (new pairing): its whole history (all its pages) counts as seen, not as hundreds missed.
                // (Int64.max marks a first sync in progress, saved with the snapshot: it survives the app being killed.)
                if data.recentsSeenUpTo == nil { data.recentsSeenUpTo = data.recents.isEmpty ? Int64.max : (data.recents.map(\.id).max() ?? 0) }
                let firstCallSync = data.recentsSeenUpTo == Int64.max
                // A call missed in the last 10 minutes that we did not know yet: notify, as Phone does.
                let known = data.recents.map(\.id).max() ?? 0
                let fresh = Int64(Date().addingTimeInterval(-600).timeIntervalSince1970 * 1000)
                for c in b.items where (c.type == 3) && c.id > known && c.date > fresh && !isBlocked(c.num) && !data.recents.isEmpty && !firstCallSync {
                    Notifications.shared.showMissedCall(c, from: useAndroidNames ? (c.name ?? displayName(c.num)) : displayName(c.num), sim: simName(c.sub))
                }
                var byId = Dictionary(uniqueKeysWithValues: data.recents.map { ($0.id, $0) })
                for c in b.items { byId[c.id] = c }
                data.recents = byId.values.sorted { $0.date > $1.date }
                if data.recents.count > 3000 { data.recents.removeLast(data.recents.count - 3000) }
                if firstCallSync && !b.more { data.recentsSeenUpTo = data.recents.map(\.id).max() ?? 0 }
                persist()
                Notifications.shared.updateBadge(unreadTotal + missedCount)
            case MsgType.callState:
                let c = try Control.body(CallInfo.self, from: payload)
                updateCall(c)
            case MsgType.callList:
                let l = try Control.body(CallList.self, from: payload)
                // The whole list (after every handshake): a call missing from it ended while the link was down.
                let live = Set(l.calls.filter { !$0.isEnded }.map(\.cid))
                activeCalls = activeCalls.filter { live.contains($0.key) }
                extensionPort.inCall = !activeCalls.isEmpty
                // A call hung up here while the link was down is ended there by reconcile, not shown again.
                for c in l.calls where c.isEnded || !calls.wasHungUpHere(c.cid) { updateCall(c) }
                calls.reconcile(with: l.calls)
                remoteCalls = calls.remote.values.sorted { $0.cid < $1.cid }
                if activeCalls.isEmpty { rtcAudioPath.stop() }
            case MsgType.callDialed:
                let r = try Control.body(OkResult.self, from: payload)
                if !r.ok { calls.dialFailed(r.err ?? "") ; lastError = String(localized: "Call failed") + (r.err.map { ": \($0)" } ?? "") }
                else { calls.dialAccepted() }
            case MsgType.audioStart:
                audio.configure(try Control.body(AudioStart.self, from: payload))
                if link.currentTransport == "relay", webrtcCallAudio { rtcAudioPath.start() }
                else { rtcAudioPath.stop() }
            case MsgType.audioUplink:
                audio.setPhoneTakesUplink(try Control.body(AudioUplink.self, from: payload).on)
            case MsgType.audioStop:
                rtcAudioPath.stop()
                audio.remoteStopped()
            case MsgType.rtc:
                let signal = try Control.body(RtcSignal.self, from: payload)
                guard RtcSignal.isValidID(signal.id) else { break }
                rtcAudioPath.receive(signal)
            case MsgType.audioStats:
                LinkJournal.shared.add("Android phone call audio: " + (try Control.body(AudioStats.self, from: payload)).summary)
            case MsgType.netState:
                let st = try Control.body(NetState.self, from: payload)
                // An error reply carries no switch values: keep the last known ones.
                if st.data == nil, var old = net {
                    // Sharing state comes from Tether itself even when the helper did not answer.
                    old.err = st.err
                    if let s = st.share { old.share = s; old.proxy = st.proxy }
                    net = old
                } else { net = st }
                // (A state pushed because the other client flipped a switch must not clear our own pending one.)
                if h.re != nil { netPending = nil }
            case MsgType.ussdResult:
                receivedUssd(try Control.body(UssdResult.self, from: payload))
            case MsgType.phoneFinding:
                let f = try Control.body(PhoneFinding.self, from: payload)
                finding = f.on
                if let e = f.err { phoneToolError = e }
            case MsgType.ringerResult:
                let r = try Control.body(RingerResult.self, from: payload)
                if let m = r.mode, var st = data.lastStatus { st.ringer = m; data.lastStatus = st }
                if let e = r.err { phoneToolError = e }
            case MsgType.selftestResult:
                selftest = try Control.body(SelftestResult.self, from: payload)
            default:
                // Extension types (x.…) and errors answering an extension's request; everything else stays ignored.
                _ = extensions.route(h, payload)
            }
        } catch {
            NSLog("[model] bad %@: %@", h.t, "\(error)")
        }
    }

    @ObservationIgnored private var contactsPageStart = true
    /// sync.ids pages collected until the last one (ranges stay sorted: pages come in order).
    @ObservationIgnored private var pendingIds = SyncIds(sms: [], calls: [])
    @ObservationIgnored private var incomingContacts: [Contact] = []

    private func updateCall(_ c: CallInfo) {
        if !c.isEnded && calls.wasHungUpHere(c.cid) {
            calls.handle(c)   // dropped; the end is asked for again if it is overdue. No call bar, no screen.
            return
        }
        if c.isEnded { activeCalls[c.cid] = nil } else { activeCalls[c.cid] = c }
        extensionPort.inCall = !activeCalls.isEmpty
        if activeCalls.isEmpty { rtcAudioPath.stop() }
        calls.handle(c)
        Router.shared.callUpdated(c)
        remoteCalls = calls.remote.values.sorted { $0.cid < $1.cid }
        #if DEBUG
        debugAutoAnswer(c)
        #endif
        // An answered or outgoing call brings the call screen up when the app is in front.
        if !c.isEnded && c.state != "ringing" && callScreen != nil && !showCallScreen && !callScreenDismissed { showCallScreen = true }
    }

    /// The user minimised the call screen for this call (a banner lets them return).
    var callScreenDismissed = false

    /// id → position in `data.sms`, so a sync page is merged in O(page) rather than O(all messages).
    @ObservationIgnored private var smsIndex: [Int64: Int] = [:]

    /// `remember`: a text from the other side makes the SIM it came in on that conversation's SIM, so the reply goes
    /// out on it (a live text, or one that arrived while the link was down; not a first sync's history, whose
    /// conversations take it from their newest text when asked, TextSim.lastIncoming).
    private func merge(sms: [Sms], notify: Bool, remember: Bool = false) {
        guard !sms.isEmpty else { return }
        var arr = data.sms
        if smsIndex.count != arr.count { smsIndex = Dictionary(arr.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a }) }
        var fresh: [Sms] = []
        for m in sms {
            if let i = smsIndex[m.id] { arr[i] = m } else { smsIndex[m.id] = arr.count; arr.append(m); fresh.append(m) }
        }
        // Drop local placeholders (negative ids) that the provider has now confirmed (same address + body).
        if arr.contains(where: { $0.id < 0 }) {
            // A provider row confirms a placeholder only if it was written after the placeholder (minus clock skew),
            // so an old identical text ("Ok") in history does not swallow a new one.
            let outgoing = sms.filter { !$0.incoming }
            if !outgoing.isEmpty {
                arr.removeAll { p in
                    guard p.id < 0, let real = outgoing.first(where: { $0.date >= p.date - 120_000 && PhoneNumber.matchKey($0.addr) == PhoneNumber.matchKey(p.addr) && $0.body == p.body }) else { return false }
                    // A new conversation's first text: its screen follows the real conversation (it went blank).
                    if p.thread != real.thread, openThread == p.thread { Router.shared.openThread = real.thread }
                    return true
                }
                smsIndex = [:]
            }
        }
        data.sms = arr
        if smsIndex.isEmpty { smsIndex = Dictionary(arr.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a }) }
        if remember {
            // Texts only (textSim): a call keeps the SIM picked in the conversation (threadSim), as SIM for calls says.
            var texts = data.textSim ?? [:]
            for m in fresh.sorted(by: { $0.date < $1.date }) where m.incoming {
                let key = PhoneNumber.matchKey(m.addr)
                if let s = m.sub, s >= 0, !key.isEmpty { texts[key] = s }
            }
            data.textSim = texts
        }
        persist()
        if notify {
            // Only texts that are still unread and recent: a reconnect must not replay old or already-read ones.
            let recent = Int64(Date().addingTimeInterval(-6 * 3600).timeIntervalSince1970 * 1000)
            for m in fresh where m.incoming && !m.read && m.date > recent && !(appActive && openThread == m.thread) && !isMuted(m.thread) && !isBlocked(m.addr) {
                Notifications.shared.showSms(m, from: displayName(m.addr), photo: photo(for: m.addr), sim: simName(m.sub))
            }
            Notifications.shared.updateBadge(unreadTotal + missedCount)
        }
    }

    func sendAudio(_ f: AudioFrame) { link.sendAudio(f) }
}

/// Hops link delegate callbacks (link queue) onto the main actor.
final class LinkBridge: TetherLinkDelegate {
    static let shared = LinkBridge()

    // DispatchQueue.main keeps events in order ("ringing" before "ended"); separate Tasks do not promise that.
    func link(_ link: TetherLink, didChange state: TetherLink.State) {
        DispatchQueue.main.async { MainActor.assumeIsolatedCompat { AppModel.shared.linkChanged(state) } }
    }
    func link(_ link: TetherLink, relayConnectionChanged connected: Bool) {
        DispatchQueue.main.async { MainActor.assumeIsolatedCompat { AppModel.shared.relaySocketConnected = connected } }
    }

    func link(_ link: TetherLink, didReceive header: MessageHeader, data: Data) {
        DispatchQueue.main.async { MainActor.assumeIsolatedCompat { AppModel.shared.received(header, data) } }
    }

    func link(_ link: TetherLink, didReceiveAudio frame: AudioFrame) {
        // Audio stays off the main thread.
        CallAudio.incoming(frame)
    }

    func link(_ link: TetherLink, didFail reason: String) {
        DispatchQueue.main.async { MainActor.assumeIsolatedCompat { AppModel.shared.linkFailed(reason) } }
    }
}
// MARK: UI status
extension AppModel {
    var uiIsReconnecting: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TetherDemoReconnecting") { return true }
        #endif
        return callLinkGraceTask != nil && !linkState.isConnected
    }

    var uiLinkIsConnected: Bool {
        linkState.isConnected && !uiIsReconnecting
    }

    var uiLastRoundTripMs: Double? { link.lastRoundTripMs.map(Double.init) }

    /// The current call's last few seconds only: the previous call's totals (lastAudioStats) made the warning stick.
    var uiRecentLossFraction: Double { activeCalls.isEmpty ? 0 : liveCallAudio?.lossFraction ?? 0 }

    var uiRecentWorstGapMs: Double? { activeCalls.isEmpty ? nil : liveCallAudio?.worstGapMs }

    var uiLinkQuality: LinkQuality {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-TetherDemoWeakLink") {
            return LinkQuality.evaluate(transport: .relay, path: .relay, lastRoundTripMs: 900,
                                        recentLossFraction: 0.12, recentWorstGapMs: nil)
        }
        #endif
        let transport: LinkQuality.Transport?
        if uiLinkIsConnected, case .connected(let name) = linkState {
            transport = name == "relay" ? .relay : .bluetooth
        } else {
            transport = nil
        }

        let path: LinkQuality.Path
        if case .webrtc = rtcAudioPath.state {
            path = .webrtc
        } else {
            path = .relay
        }

        // The relay's keep-alive round trip says nothing about a call whose audio goes over WebRTC: judged by what is heard.
        return LinkQuality.evaluate(
            transport: transport,
            path: path,
            lastRoundTripMs: path == .webrtc ? nil : uiLastRoundTripMs,
            recentLossFraction: uiRecentLossFraction,
            recentWorstGapMs: uiRecentWorstGapMs
        )
    }
}
