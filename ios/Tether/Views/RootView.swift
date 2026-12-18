import Observation
import SwiftUI
import TetherCore

struct RootView: View {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router
    /// The call screen zooms out of the call bar above the tabs (like Music's mini player), not up as a sheet.
    @Namespace private var callTransition

    private enum PendingAlert: Identifiable {
        case dial(Router.DialRequest)
        case pair(Router.PairRequest)
        var id: UUID {
            switch self {
            case .dial(let r): r.id
            case .pair(let r): r.id
            }
        }
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        @Bindable var router = router
        @Bindable var model = model
        let hasCall = model.callScreen != nil
        let hasBottomAccessory = hasCall || !model.remoteCalls.isEmpty
        let showCall = model.showCallScreen && hasCall
        let showUssd = model.showUssd   // read here, like showCall: the sheet follows it
        let pairReq = router.pairRequest
        let dialReq = router.dialRequest
        let pendingAlert: PendingAlert? = pairReq.map(PendingAlert.pair) ?? dialReq.map(PendingAlert.dial)
        TabView(selection: $router.tab) {
            Tab("Recents", systemImage: "clock", value: Router.Tab.recents) {
                RecentsView()
            }
            .badge(model.missedCount)
            Tab("Contacts", systemImage: "person.crop.circle", value: Router.Tab.contacts) {
                ContactsView()
            }
            Tab("Keypad", systemImage: "circle.grid.3x3.fill", value: Router.Tab.keypad) {
                KeypadView()
            }
            Tab("Messages", systemImage: "message", value: Router.Tab.messages) {
                MessagesView()
            }
            .badge(model.unreadTotal)
            Tab("Link", systemImage: "antenna.radiowaves.left.and.right", value: Router.Tab.link) {
                LinkView()
            }
        }
        .tabBarMinimizeBehavior(router.messagesSearching ? .never : .onScrollDown)
        .modifier(TabViewBottomAccessoryModifier(isEnabled: hasBottomAccessory, transition: callTransition))
        .overlay(alignment: .bottom) {
            if model.lastError != nil || model.notice != nil {
                ToastStack()
                    .frame(maxWidth: 420)
                    .padding(.horizontal, 40)
                    .padding(.bottom, hasBottomAccessory ? 122 : 76)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .alert(item: Binding(
            get: { pendingAlert },
            set: { if $0 == nil { router.pairRequest = nil; router.dialRequest = nil } }
        )) { item in
            switch item {
            case .dial(let req):
                let linked = model.linkState.isConnected
                let who = model.name(for: req.number)
                return Alert(
                    title: Text("Call \(who ?? model.formatted(req.number))?"),
                    message: Text(linked
                        ? (who == nil ? "The call goes through your Android phone." : "\(model.formatted(req.number)) · through your Android phone.")
                        : "The Android phone is not connected. Keep it nearby and open the Link tab, then call from the Keypad."),
                    primaryButton: .default(Text(linked ? "Call" : "Show in Keypad")) {
                        if linked { model.call(req.number) } else { router.keypadNumber = req.number }
                    },
                    secondaryButton: .cancel { router.keypadNumber = req.number })
            case .pair(let req):
                let name = req.code.deviceName.isEmpty ? String(localized: "the Android phone") : req.code.deviceName
                return Alert(
                    title: Text("Pair with \(name)?"),
                    message: Text(model.isPaired
                        ? "This replaces the current pairing and removes the synced data from this iPhone."
                        : "Calls, texts, contacts and call history of that phone will come to this iPhone over Bluetooth."),
                    primaryButton: .default(Text("Pair")) { model.pair(req.code) },
                    secondaryButton: .cancel())
            }
        }
        // First launch: nothing to show until paired, so start on the Link tab with the setup steps.
        .onAppear {
            if !model.isPaired && router.pairRequest == nil && router.dialRequest == nil { router.tab = .link }
            #if DEBUG
            // -TetherOpenURL <url>: open a link as if from outside (screenshots of the pairing question).
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-TetherOpenURL"), i + 1 < args.count, let u = URL(string: args[i + 1]) { router.open(url: u) }
            #endif
        }
        .animation(.default, value: model.lastError)
        .animation(.default, value: model.notice)
        .fullScreenCover(isPresented: Binding(get: { showCall },
                                              set: {
            model.showCallScreen = $0
            // Closed by the system (the zoom's drag-down): like the hide button, so call updates don't reopen it.
            if !$0 { model.callScreenDismissed = true }
        })) {
            // Presented content does not always inherit environment objects: pass them explicitly.
            InCallView().environment(\.appModel, AppModel.shared).environment(\.router, Router.shared)
                .navigationTransition(.zoom(sourceID: CallBottomAccessory.transitionID, in: callTransition))
        }
        .sheet(isPresented: Binding(get: { showUssd }, set: { if !$0 { model.closeUssd() } })) {
            UssdSheet().environment(\.appModel, AppModel.shared)
        }
        .modifier(CallSimQuestion())
        .modifier(BusyDialQuestion())
        .tint(Color("AccentColor"))
        .task {
            if !model.isPaired { router.tab = .link }
        }
    }
}

private struct TabViewBottomAccessoryModifier: ViewModifier {
    let isEnabled: Bool
    let transition: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isEnabled) {
                CallBottomAccessory(transition: transition)
            }
        } else {
            content.overlay(alignment: .bottom) {
                if isEnabled {
                    CallBottomAccessory(transition: transition)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 76)
                }
            }
        }
    }
}

private struct LinkStatusModifier: ViewModifier {
    @Environment(\.appModel) private var model

    func body(content: Content) -> some View {
        content.toolbar {
            if model.isPaired {
                ToolbarItem(placement: .principal) { LinkStatusBadge() }
            }
        }
    }

}

/// Navigation-bar capsule: connected → each SIM's bars and network, plus battery;
/// otherwise the link state (orange while it is coming up, red when something needs fixing).
/// Tapping it opens the Link tab.
private struct LinkStatusBadge: View {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        Button {
            router.tab = .link
        } label: {
            HStack(spacing: 8) {
                if model.uiLinkIsConnected {
                    ConnectionQualityDot(quality: model.uiLinkQuality)
                        .accessibilityIdentifier("link.quality")
                    if let s = model.status {
                        ForEach(s.sims) { sim in SimStatus(sim: sim, showName: false) }
                        HStack(spacing: 3) {
                            Image(systemName: s.charging ? "battery.100.bolt" : batteryIcon(s.battery))
                            Text("\(s.battery)%").font(.caption2.monospacedDigit())
                        }
                        .foregroundStyle(s.battery <= 15 && !s.charging ? Color.red : Color.secondary)
                    }
                } else {
                    if waiting {
                        ProgressView().controlSize(.mini).tint(.orange)
                    } else {
                        Image(systemName: "exclamationmark.circle.fill")
                    }
                    Text(verbatim: model.uiIsReconnecting
                        ? String(localized: "Connecting…")
                        : linkStateDescription(model.linkState, isPaired: true))
                        .font(.footnote.weight(.semibold))
                }
            }
            .font(.caption2)
            .foregroundStyle(model.uiLinkIsConnected ? Color.primary : (waiting ? Color.orange : Color.red))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .glassEffect(
                model.uiLinkIsConnected
                    ? .regular.interactive()
                    : .regular.tint((waiting ? Color.orange : Color.red).opacity(0.15)).interactive(),
                in: .capsule
            )
            .contentTransition(.opacity)
            .animation(.smooth, value: model.linkState)
            .animation(.smooth, value: model.uiIsReconnecting)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("link.badge")
    }

    private var waiting: Bool {
        if model.uiIsReconnecting { return true }
        switch model.linkState {
        case .connecting, .handshaking, .searching: return true
        default: return false
        }
    }

    private func batteryIcon(_ p: Int) -> String {
        switch p {
        case ..<13: "battery.0"
        case ..<38: "battery.25"
        case ..<63: "battery.50"
        case ..<88: "battery.75"
        default: "battery.100"
        }
    }
}

private func linkStateDescription(_ state: TetherLink.State, isPaired: Bool) -> String {
    switch state {
    case .connected: String(localized: "Connected")
    case .connecting, .handshaking: String(localized: "Connecting…")
    case .poweredOff: String(localized: "Bluetooth is off")
    case .unauthorized: String(localized: "Bluetooth not allowed")
    case .unpaired: String(localized: "Not paired")
    case .searching: isPaired ? String(localized: "Searching…") : String(localized: "Not paired")
    }
}




private struct ToastStack: View {
    @Environment(\.appModel) private var model

    var body: some View {
        VStack(spacing: 8) {
            if let error = model.lastError {
                Button {
                    model.lastError = nil
                } label: {
                    Text(error)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .foregroundStyle(.primary)
                        .glassEffect(.regular, in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("toast.error")
            }
            if let notice = model.notice {
                // Sized to its text, like iOS's own small notices; a long one wraps instead of filling the width.
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .foregroundStyle(.primary)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityIdentifier("toast.notice")
            }
        }
    }
}

/// The call above the tab bar, laid out like the system's own accessories (Music's mini player): one row, plain glyph
/// buttons on the accessory's glass (no glass on glass), and a compact form when the tab bar minimizes beside it.
/// A second call (or a call on another device) is summarized as "+N" instead of stacking rows the accessory can't fit.
private struct CallBottomAccessory: View {
    static let transitionID = "call.bar"

    @Environment(\.appModel) private var model
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let transition: Namespace.ID

    private var compact: Bool { placement == .inline }

    var body: some View {
        if let call = model.callScreen {
            callRow(call, extra: model.remoteCalls.count + (call.other == nil ? 0 : 1))
        } else if let remote = model.remoteCalls.first {
            remoteRow(remote, extra: model.remoteCalls.count - 1)
        }
    }

    private func callRow(_ call: CallScreen, extra: Int) -> some View {
        HStack(spacing: compact ? 8 : 12) {
            Button {
                model.callScreenDismissed = false
                model.showCallScreen = true
            } label: {
                HStack(spacing: compact ? 8 : 10) {
                    Avatar(name: displayName(call), photo: model.photo(for: call.number), size: Self.avatarSize)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(displayName(call) + (extra > 0 ? "  +\(extra)" : ""))
                            .font(compact ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                            .lineLimit(1)
                        CallStatusText(call: call, reconnecting: model.uiIsReconnecting, connecting: model.dialWaitingForLink)
                            .font(.caption)
                            .foregroundStyle(call.state == "ringing" ? Color.green : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("call.return")

            if call.state == "ringing" && call.incoming {
                glyphButton("phone.down.fill", fill: .red, label: "Decline", id: "call.accessory.decline") {
                    model.calls.end(call.uuid)
                }
                glyphButton("phone.fill", fill: .green, label: "Answer", id: "call.accessory.answer") {
                    // A call waiting: Answer holds the call in progress. Where that call cannot be held, the call
                    // screen asks (End & Accept) instead of ending it unasked.
                    if call.answers.contains(.holdAndAnswer) {
                        model.calls.answerWaiting(call.uuid, endingOthers: false)
                    } else if call.answers == [.answer] {
                        model.calls.answer(call.uuid)
                    } else {
                        model.callScreenDismissed = false
                        model.showCallScreen = true
                    }
                }
            } else {
                if !compact && call.state != "ended" {
                    Button {
                        model.calls.setMuted(call.uuid, !call.muted)
                    } label: {
                        Image(systemName: call.muted ? "mic.slash.fill" : "mic.fill")
                            .font(.title3)
                            .foregroundStyle(call.muted ? Color.orange : Color.primary)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Mute"))
                    .accessibilityValue(call.muted ? Text("On") : Text("Off"))
                    .accessibilityIdentifier("call.accessory.mute")
                }
                glyphButton("phone.down.fill", fill: .red, label: "End call", id: "call.accessory.end") {
                    model.calls.end(call.uuid)
                }
            }
        }
        .padding(.horizontal, compact ? 10 : 14)
        .matchedTransitionSource(id: Self.transitionID, in: transition)
    }

    private func remoteRow(_ call: CallInfo, extra: Int) -> some View {
        HStack(spacing: compact ? 8 : 12) {
            Avatar(name: model.displayName(call.num), photo: model.photo(for: call.num), size: Self.avatarSize)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.displayName(call.num) + (extra > 0 ? "  +\(extra)" : ""))
                    .font(compact ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(1)
                if !compact {
                    Text("On \(call.at ?? String(localized: "another device"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.calls.take(call.cid)
            } label: {
                if compact {
                    Image(systemName: "arrow.down.right.circle.fill")
                        .font(.title3)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                } else {
                    Text("Move here")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Color.accentColor.opacity(0.15), in: .capsule)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .accessibilityLabel(Text("Move here"))
            .accessibilityIdentifier("remote.call.move.\(call.cid)")
        }
        .padding(.horizontal, compact ? 10 : 14)
    }

    /// Avatar and button sizes are the same in both placements: the system morphs the accessory between them, and
    /// sizes animating inside that morph drew the glyphs away from their circles.
    private static let avatarSize: CGFloat = 28

    /// A small filled circle with a white glyph: sized to sit inside the accessory capsule, never over its edge.
    private func glyphButton(_ symbol: String, fill: Color, label: LocalizedStringKey, id: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(fill, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }

    private func displayName(_ call: CallScreen) -> String {
        (model.useAndroidNames ? call.name : nil) ?? model.name(for: call.number) ?? model.formatted(call.number)
    }
}

struct SimStatus: View {
    let sim: SimInfo
    var showName = true

    var body: some View {
        HStack(spacing: 3) {
            if showName { Text(sim.name).font(.caption2).lineLimit(1) }
            if sim.hasService {
                SignalBars(level: sim.signal)
                if let n = sim.net { Text(n).font(.caption2.weight(.semibold)) }
                if sim.roaming == true { Text("R").font(.caption2.weight(.bold)).foregroundStyle(.orange) }
            } else {
                Text(sim.service == "emergency" ? "SOS" : String(localized: "No service")).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct SignalBars: View {
    let level: Int
    var body: some View {
        HStack(alignment: .bottom, spacing: 1) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < level ? Color.primary : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: CGFloat(4 + i * 2))
            }
        }
        .accessibilityLabel(Text("Signal \(level) of 4"))
    }
}

/// The status pill's dot: its colour is the link's quality (green good, yellow fair, orange poor), so no second
/// signal glyph sits next to the SIM's own bars.
struct ConnectionQualityDot: View {
    let quality: LinkQuality

    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .accessibilityElement()
            .accessibilityLabel(Text("Connection: \(localizedLabel)"))
    }

    private var color: Color {
        switch quality.label {
        case .excellent, .good: .green
        case .fair: .yellow
        case .poor: .orange
        case .noConnection: .red
        }
    }

    private var localizedLabel: String {
        switch quality.label {
        case .excellent: String(localized: "Excellent")
        case .good: String(localized: "Good")
        case .fair: String(localized: "Fair")
        case .poor: String(localized: "Poor")
        case .noConnection: String(localized: "No connection")
        }
    }
}

@MainActor
private enum AvatarImageCache {
    private final class Entry: NSObject {
        let image: UIImage?
        init(image: UIImage?) { self.image = image }
    }

    private static let images: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 128
        return cache
    }()

    static func image(for base64: String) -> UIImage? {
        let key = "\(base64.hashValue):\(base64.utf8.count)" as NSString
        if let cached = images.object(forKey: key) { return cached.image }
        let image = Data(base64Encoded: base64).flatMap { UIImage(data: $0) }
        images.setObject(Entry(image: image), forKey: key)
        return image
    }
}

struct Avatar: View {
    /// `.accent`: the app's lists. `.monogram`: on the dark call screen, a neutral grey disc like a contact monogram.
    enum Style { case accent, monogram }

    let name: String
    var photo: String? = nil
    var size: CGFloat = 40
    var style: Style = .accent

    var body: some View {
        Group {
            if let photo, let img = AvatarImageCache.image(for: photo) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    switch style {
                    case .accent:
                        LinearGradient(colors: [Color("AccentColor").opacity(0.84), Color("AccentColor")],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    case .monogram:
                        LinearGradient(colors: [Color.gray.mix(with: .white, by: 0.25), Color.gray.mix(with: .black, by: 0.2)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    let glyph = style == .monogram ? Color.white : Color(.systemBackground)
                    if let text = AvatarImage.initials(name) {
                        Text(text).font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(glyph)
                    } else {
                        Image(systemName: "person.fill").font(.system(size: size * 0.5)).foregroundStyle(glyph)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// SIM choice for a call or a conversation.
struct SimPicker: View {
    @Environment(\.appModel) private var model
    @Binding var sub: Int?
    /// Set beside a message field: the button is a glass capsule of the field's one-line height, as the button
    /// beside the field in Messages is.
    var height: CGFloat? = nil

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        if model.sims.count > 1 {
            Menu {
                ForEach(model.sims) { sim in
                    Button {
                        sub = sim.sub
                    } label: {
                        Label("\(sim.name) · \(sim.carrier)", systemImage: sub == sim.sub ? "checkmark" : "simcard")
                    }
                }
                .onAppear { hideKeyboard() }   // the menu must not open under / over the keyboard
            } label: {
                if let height {
                    // A round glass button of the field's height, as the "+" beside the field in Messages: the SIM card
                    // with the chosen SIM's initial on it. Its full name is the button's accessibility label.
                    ZStack {
                        Image(systemName: "simcard.fill").font(.system(size: height * 0.52))
                            .foregroundStyle(Color.accentColor)
                        Text(String(label.prefix(1)).uppercased())
                            .font(.system(size: height * 0.26, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .offset(y: height * 0.04)
                    }
                    .frame(width: height, height: height)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(label))
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "simcard")
                        Text(label).font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                }
            }
            .accessibilityIdentifier("sim.picker")
        }
    }

    private var label: String {
        guard let sim = model.sims.first(where: { $0.sub == sub }) else { return String(localized: "SIM") }
        return sim.name.isEmpty ? "SIM \(sim.slot + 1)" : sim.name
    }
}

extension Date {
    init(millis: Int64) { self.init(timeIntervalSince1970: Double(millis) / 1000) }
}

func shortTime(_ ms: Int64) -> String {
    let d = Date(millis: ms)
    if Calendar.current.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
    if Calendar.current.isDateInYesterday(d) { return String(localized: "Yesterday") }
    return d.formatted(.dateTime.day().month(.abbreviated))
}


/// Puts the keyboard away (before a menu, sheet or dialog opens over a text field).
@MainActor func hideKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

extension View {
    /// Adds link state to each tab root without pinning it above pushed screens.
    func linkStatus() -> some View {
        modifier(LinkStatusModifier())
    }

    /// A "Done" button above number / phone pads, which have no return key to close them.
    func keyboardDoneButton() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { hideKeyboard() }.fontWeight(.semibold)
            }
        }
    }
}
