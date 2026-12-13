import Perception
import SwiftUI
import TetherCore

struct RecentsView: View {
    @Environment(\.appModel) private var model
    @State private var missedOnly = false
    @State private var search = ""
    @State private var blocking: String?
    @State private var clearing = false

    /// Calls back on the SIM the call used (as Phone does); an entry without one goes by Link › SIM for calls.
    private func callBack(_ e: CallEntry) {
        if let sub = e.sub { model.dial(e.num, sub: sub) } else { model.call(e.num) }
    }

    private func message(_ num: String) {
        Router.shared.tab = .messages
        if let t = model.thread(for: num) { Router.shared.openThread = t } else { Router.shared.compose(to: num) }
    }

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(entries) { e in
                        HStack(spacing: 12) {
                    Image(systemName: icon(e.type)).foregroundStyle(e.type == 3 || e.type == 5 ? .red : .secondary).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.useAndroidNames ? (e.name ?? model.displayName(e.num)) : model.displayName(e.num))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(e.type == 3 ? .red : .primary)
                        HStack(spacing: 4) {
                            if let sim = model.simName(e.sub) {
                                Text(sim)
                                if e.dur > 0 { Text("·") }
                            }
                            if e.dur > 0 { Text(Duration.seconds(e.dur).formatted(.time(pattern: .minuteSecond))) }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(shortTime(e.date)).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .accessibilityIdentifier("recent.\(e.id)")
                .onTapGesture { callBack(e) }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    // Like Phone: a swipe deletes the entry at once (from the Android phone and every device).
                    Button(role: .destructive) { model.deleteRecents([e.id]) } label: { Label("Delete", systemImage: "trash") }
                    Button { message(e.num) } label: { Label("Message", systemImage: "message") }.tint(.teal)
                }
                .contextMenu {
                    Button { callBack(e) } label: { Label("Call", systemImage: "phone") }
                    Button { message(e.num) } label: { Label("Message", systemImage: "message") }
                    Button { UIPasteboard.general.string = e.num } label: { Label("Copy", systemImage: "doc.on.doc") }
                    if model.isBlocked(e.num) {
                        Button { model.setBlocked(e.num, false) } label: { Label("Unblock this Caller", systemImage: "hand.raised.slash") }
                    } else {
                        Button(role: .destructive) { blocking = e.num } label: { Label("Block this Caller", systemImage: "hand.raised") }
                    }
                    Button(role: .destructive) { model.deleteRecents([e.id]) } label: { Label("Delete from Recents", systemImage: "trash") }
                }
                    }
                } header: {
                    Picker("", selection: $missedOnly) {
                        Text("All").tag(false)
                        Text("Missed").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                    .accessibilityIdentifier("recents.filter")
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }
            }
            .listStyle(.plain)
            .accessibilityIdentifier("recents.list")
            .searchable(text: $search, prompt: Text("Search name or number"))
            .scrollDismissesKeyboard(.immediately)
            .refreshable { model.requestSync() }
            .navigationTitle("Recents")
            .navigationBarTitleDisplayMode(.large)
            .onAppear { model.markRecentsSeen() }
            // Seen only while the user can see it: a call missed in the background keeps its badge.
            .onChangeCompat(of: model.data.recents.first?.id) { _ in if Router.shared.tab == .recents && model.appActive { model.markRecentsSeen() } }
            .onChangeCompat(of: model.appActive) { on in if on && Router.shared.tab == .recents { model.markRecentsSeen() } }
            .overlay {
                if !search.isEmpty && entries.isEmpty { EmptyStateView(searchText: search) }
            }
            .overlay {
                if model.data.recents.isEmpty { EmptyStateView("No recent calls", systemImage: "clock") }
            }
            .confirmationDialog(blocking.map { model.displayName($0) } ?? "",
                                isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }), titleVisibility: .visible) {
                if let n = blocking { Button("Block Contact", role: .destructive) { model.setBlocked(n, true) } }
            } message: {
                Text("You will not receive phone calls or messages from people on the block list.")
            }
            .confirmationDialog("Clear All Recents", isPresented: $clearing, titleVisibility: .hidden) {
                Button("Clear All Recents", role: .destructive) { model.clearRecents() }
            } message: {
                Text("The call history will be deleted from your Android phone and all your devices.")
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Clear") { clearing = true }
                        .disabled(model.data.recents.isEmpty || !model.linkState.isConnected)
                        .accessibilityIdentifier("recents.clear")
                }
            }
            .linkStatus()
        }
    }

    private var entries: [CallEntry] {
        var list = model.data.recents
        if missedOnly { list = list.filter { $0.type == 3 || $0.type == 5 } }
        if !search.isEmpty {
            list = list.filter { e in
                SearchText.matches(search,
                                   names: [(model.useAndroidNames ? e.name : nil) ?? "", model.name(for: e.num) ?? ""],
                                   numbers: [e.num])
            }
        }
        return Array(list.prefix(500))
    }

    private func icon(_ type: Int) -> String {
        switch type {
        case 1: "phone.arrow.down.left"
        case 2: "phone.arrow.up.right"
        case 3, 5: "phone.down"
        case 6: "nosign"
        default: "phone"
        }
    }
}

struct KeypadView: View {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router
    @State private var number = ""
    @State private var longPressedZero = false
    @State private var sub: Int?

    private let keys: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            VStack(spacing: 18) {
            Spacer()
            Text(number.isEmpty ? " " : model.formatted(number))
                .font(.system(size: 36, weight: .regular, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.5)
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityIdentifier("keypad.number")
                .contextMenu {
                    Button { if let s = UIPasteboard.general.string { number = PhoneNumber.digits(s) } } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                }
            if let name = model.name(for: number), !number.isEmpty {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
            } else {
                Button { if let s = UIPasteboard.general.string { number = PhoneNumber.digits(s) } } label: {
                    Label("Paste", systemImage: "doc.on.clipboard").font(.caption)
                }
            }
            SimPicker(sub: $sub)
            VStack(spacing: 14) {
                ForEach(keys.indices, id: \.self) { r in
                    HStack(spacing: 26) {
                        ForEach(keys[r], id: \.0) { k in
                            Button { if k.0 == "0" && longPressedZero { longPressedZero = false } else { longPressedZero = false; number.append(k.0) } } label: {
                                KeypadKeyLabel(digit: k.0, letters: k.1)
                                .frame(width: 78, height: 78)
                                .background(Color(.secondarySystemBackground), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("key.\(k.0)")
                            // Hold 0 for "+" (the tap that ends the hold must not add a 0 as well).
                            .simultaneousGesture(LongPressGesture().onEnded { _ in if k.0 == "0" { number.append("+"); longPressedZero = true } })
                        }
                    }
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            HStack(spacing: 26) {
                Color.clear.frame(width: 78, height: 78)
                // A carrier code (*100#, *140*1#…) is a USSD request, answered in the USSD sheet, not a call: dialed as a
                // call it ran on the Android phone's own screen and nothing came back here (owner, 2026-12-01).
                Button { if UssdCode.isValid(number) { model.startUssd(number, sub: sub) } else { model.dial(number, sub: sub) } } label: {
                    Image(systemName: "phone.fill").font(.system(size: 30)).foregroundStyle(.white).accessibilityLabel(Text("Call"))
                        .frame(width: 78, height: 78).background(.green, in: Circle())
                }
                .disabled(number.isEmpty || !model.linkState.isConnected)
                .accessibilityIdentifier("keypad.call")
                Button { if !number.isEmpty { number.removeLast() } } label: {
                    Image(systemName: "delete.left").font(.system(size: 24)).frame(width: 78, height: 78).accessibilityLabel(Text("Delete"))
                }
                // Held: clears the whole number, as in Tether Client and the Phone app (#101).
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in number = "" })
                .accessibilityIdentifier("keypad.delete")
                .accessibilityAction(named: Text("Clear")) { number = "" }
                .opacity(number.isEmpty ? 0 : 1)
            }
            .environment(\.layoutDirection, .leftToRight)
            Spacer()
        }
        .onAppear {
            if sub == nil { sub = model.keypadSim }
            #if DEBUG
            // -TetherDemoKeypad <digits>: a typed number, to check the as-you-type grouping.
            let args = ProcessInfo.processInfo.arguments
            if number.isEmpty, let i = args.firstIndex(of: "-TetherDemoKeypad"), i + 1 < args.count { number = args[i + 1] }
            #endif
            takeRouted()
        }
        .onChangeCompat(of: router.keypadNumber) { _ in takeRouted() }
            // No title, but the bar stays so the link status capsule shows here as on the other tabs.
            .navigationBarTitleDisplayMode(.inline)
            .linkStatus()
        }
    }

    /// One key: every digit sits on the same line, letters or not ("1" used to sit lower than "2" and "3"), and
    /// "*" / "#" are centred in their circles, as in the Phone app.
    private struct KeypadKeyLabel: View {
        let digit: String
        let letters: String

        var body: some View {
            ZStack {
                Text(digit)
                    .font(.system(size: digit == "*" ? 40 : 32, weight: .regular, design: .rounded))
                    .offset(y: digit == "*" ? 4 : (digit == "#" ? 0 : -6))
                if !letters.isEmpty {
                    Text(letters)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .offset(y: 18)
                }
            }
        }
    }

    /// A number from a link the owner did not call yet (cancelled, or the Android phone was not connected).
    private func takeRouted() {
        guard let n = router.keypadNumber else { return }
        number = n
        router.keypadNumber = nil
    }
}
