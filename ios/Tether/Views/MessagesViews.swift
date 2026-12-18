import SwiftUI
import TetherCore

struct MessagesView: View {
    private enum ConversationFilter: Hashable {
        case all, unread, known, unknown
    }

    @Environment(\.appModel) private var model
    @Environment(\.router) private var router
    @State private var search = ""
    @State private var path: [Int64] = []
    /// The tab bar is away inside a conversation; changed with an animation as the path changes (see the toolbar).
    @State private var inConversation = false
    @State private var composing = false
    @State private var composeTo = ""
    @State private var deleting: Conversation?
    @State private var blocking: String?
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<Int64> = []
    @State private var filter: ConversationFilter = .all
    @State private var confirmDeleteSelected = false
    @State private var confirmReadAll = false

    private var selecting: Bool { editMode.isEditing }
    private var visibleConversations: [Conversation] {
        switch filter {
        case .all:
            return model.conversations
        case .unread:
            return model.conversations.filter { $0.unread > 0 }
        case .known:
            return model.conversations.filter { model.contact(for: $0.address) != nil }
        case .unknown:
            return model.conversations.filter { model.contact(for: $0.address) == nil }
        }
    }
    /// Only conversations that are still on screen are acted on: one deleted or filtered out meanwhile is not.
    private var selected: [Conversation] { visibleConversations.filter { selection.contains($0.thread) } }

    private func startSelecting() {
        hideKeyboard()
        search = ""
        selection = []
        withAnimation { editMode = .active }
    }

    private func finishSelecting() {
        selection = []
        withAnimation { editMode = .inactive }
    }

    /**
     * The list always has a selection, so it offers the two-finger swipe that selects several conversations at once, as
     * Messages does (#93). Outside selecting, a row the list selects by a tap is opened and not kept (since 1.3.1 a tap
     * must open the conversation); several rows (the two-finger swipe) start selecting with them. While searching, a
     * conversation hit is tagged with its thread and a message hit with its message id negated (ids of the two kinds
     * overlap); either opens its conversation and is never kept.
     */
    private var listSelection: Binding<Set<Int64>> {
        Binding(get: { selecting ? selection : [] }, set: { new in
            if selecting { selection = new; return }
            if !search.isEmpty {
                guard let tag = new.first else { return }
                if tag < 0 {
                    if let m = model.allSms.first(where: { $0.id == -tag }) { path = [m.thread] }
                } else {
                    path = [tag]
                }
                return
            }
            if new.count > 1 {
                hideKeyboard()
                selection = new
                withAnimation { editMode = .active }
            } else if let t = new.first {
                path = [t]
            }
        })
    }

    @ViewBuilder private func muteButton(_ c: Conversation) -> some View {
        let muted = model.isMuted(c.thread)
        Button { model.setMuted(c.thread, !muted) } label: {
            Label(muted ? "Show Alerts" : "Hide Alerts", systemImage: muted ? "bell" : "bell.slash")
        }
    }

    @ViewBuilder private func conversationMenu(_ c: Conversation) -> some View {
        muteButton(c)
        if model.isBlocked(c.address) {
            Button { model.setBlocked(c.address, false) } label: { Label("Unblock", systemImage: "hand.raised.slash") }
        } else {
            Button(role: .destructive) { blocking = c.address } label: { Label("Block", systemImage: "hand.raised") }
        }
        Button(role: .destructive) { deleting = c } label: { Label("Delete", systemImage: "trash") }
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack(path: $path) {
            // A tap on a row opens it, two fingers swiped down the rows select them (listSelection).
            List(selection: listSelection) {
                // As Messages searches: conversations whose name or number matches, then the messages whose text does.
                if !search.isEmpty && !selecting {
                    let people = conversationHits
                    let texts = messageHits
                    if people.isEmpty && texts.isEmpty { Text("No results").foregroundStyle(.secondary) }
                    if !people.isEmpty {
                        Section {
                            ForEach(people) { c in
                                NavigationLink(value: c.thread) { ConversationRow(conversation: c) }
                                    .tag(c.thread)
                                    .accessibilityIdentifier("searchConversation.\(c.thread)")
                            }
                        } header: { searchHeader("Conversations") }
                    }
                    if !texts.isEmpty {
                        Section {
                            ForEach(texts) { m in
                                NavigationLink(value: m.thread) { MessageHitRow(sms: m, query: search) }
                                    .tag(-m.id)
                                    .accessibilityIdentifier("searchHit.\(m.id)")
                            }
                        } header: { searchHeader("Messages") }
                    }
                } else {
                    ForEach(visibleConversations) { c in
                        NavigationLink(value: c.thread) { ConversationRow(conversation: c) }
                            .accessibilityIdentifier("conversation.\(c.thread)")
                            .swipeActions(edge: .leading) {
                                if c.unread > 0 {
                                    Button { model.markRead(threads: [c.thread]) } label: { Label("Read", systemImage: "envelope.open") }
                                        .tint(.blue)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                muteButton(c)
                                Button(role: .destructive) { deleting = c } label: { Label("Delete", systemImage: "trash") }
                            }
                            .contextMenu { conversationMenu(c) }
                    }
                }
            }
            .listStyle(.plain)
            // Results and the conversation list are separate lists, as in Messages: leaving a scrolled search used to
            // keep the results' offset, so the list came back half-way down under a blurred band, title and search gone.
            .id(!search.isEmpty && !selecting)
            .accessibilityIdentifier("messages.list")
            .environment(\.editMode, $editMode)
            .overlay {
                if model.conversations.isEmpty && search.isEmpty {
                    EmptyStateView(model.syncing ? "Syncing…" : "No messages",
                                           systemImage: "message",
                                           description: Text(model.isPaired ? "" : "Pair with your Android phone in the Link tab."))
                } else if visibleConversations.isEmpty && search.isEmpty {
                    if filter == .unread {
                        EmptyStateView("No Unread Messages", systemImage: "envelope.open")
                    } else {
                        EmptyStateView("No messages", systemImage: "message")
                    }
                }
            }
            .confirmationDialog("\(selected.count) Selected", isPresented: $confirmDeleteSelected, titleVisibility: .visible) {
                Button(selected.count == 1 ? LocalizedStringKey("Delete Conversation") : LocalizedStringKey("Delete \(selected.count) Conversations"),
                       role: .destructive) {
                    model.deleteConversations(selected.map(\.thread))
                    finishSelecting()
                }
            } message: {
                Text(selected.count == 1 ? LocalizedStringKey("This conversation will be deleted from your Android phone and all your devices.")
                     : LocalizedStringKey("These conversations will be deleted from your Android phone and all your devices."))
            }
            .confirmationDialog(deleting.map { model.displayName($0.address) } ?? "",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                if let c = deleting {
                    Button("Delete Conversation", role: .destructive) { model.deleteConversation(c.thread) }
                }
            } message: {
                Text("This conversation will be deleted from your Android phone and all your devices.")
            }
            .confirmationDialog(blocking.map { model.displayName($0) } ?? "",
                                isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }), titleVisibility: .visible) {
                if let n = blocking {
                    Button("Block Contact", role: .destructive) { model.setBlocked(n, true) }
                }
            } message: {
                Text("You will not receive phone calls or messages from people on the block list.")
            }
            .confirmationDialog("", isPresented: $confirmReadAll, titleVisibility: .hidden) {
                Button("Read All") { model.markAllRead() }
                    .accessibilityIdentifier("messages.readAllConfirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(model.unreadTotal) unread messages will be marked as read here, on your Android phone and on your other devices.")
            }
            .searchable(text: $search, prompt: Text("Search messages"))
            .scrollDismissesKeyboard(.immediately)
            .refreshable { model.requestSync() }
            .navigationTitle(filter == .unread ? LocalizedStringKey("Unread") : LocalizedStringKey("Messages"))
            .navigationBarTitleDisplayMode(.large)
            // Like Messages: no tab bar inside a conversation (it sat under the composer and the keyboard). Keyed on the
            // path, not set by the conversation: a pop then brings the tab bar (and the call bar on it) back as it
            // starts, instead of both jumping in after the conversation has slid away.
            .toolbar(selecting || inConversation ? .hidden : .automatic, for: .tabBar)
            .onChangeCompat(of: path.isEmpty) { empty in withAnimation(.smooth) { inConversation = !empty } }
            .onChangeCompat(of: !search.isEmpty && !selecting) { router.messagesSearching = $0 }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if selecting {
                        let all = !visibleConversations.isEmpty && selected.count == visibleConversations.count
                        Button(all ? LocalizedStringKey("Deselect All") : LocalizedStringKey("Select All")) {
                            selection = all ? [] : Set(visibleConversations.map(\.thread))
                        }
                        .accessibilityIdentifier("messages.selectAll")
                    } else {
                        Menu {
                            Button { filter = .all } label: {
                                Label("All Messages", systemImage: filter == .all ? "checkmark" : "message")
                            }
                            Button { filter = .unread } label: {
                                Label("Unread", systemImage: filter == .unread ? "checkmark" : "message.badge")
                            }
                            Button { filter = .known } label: {
                                Label("Known Senders", systemImage: filter == .known ? "checkmark" : "person.crop.circle")
                            }
                            Button { filter = .unknown } label: {
                                Label("Unknown Senders", systemImage: filter == .unknown ? "checkmark" : "questionmark.circle")
                            }
                            Divider()
                            Button { confirmReadAll = true } label: { Label("Read All", systemImage: "envelope.open") }
                                .disabled(model.unreadTotal == 0)
                            Button { startSelecting() } label: { Label("Select Messages", systemImage: "checkmark.circle") }
                                .disabled(model.conversations.isEmpty)
                        } label: {
                            Label("Filter", systemImage: "line.3.horizontal.decrease")
                                .labelStyle(.iconOnly)
                        }
                        .accessibilityLabel(Text("Filter"))
                        .accessibilityIdentifier("messages.edit")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if selecting {
                        Button { finishSelecting() } label: { Text("Done").fontWeight(.semibold) }
                            .accessibilityIdentifier("messages.done")
                    } else {
                        Button { hideKeyboard(); composing = true } label: { Image(systemName: "square.and.pencil") }
                            .disabled(!model.linkState.isConnected)
                            .accessibilityLabel(Text("New message"))
                            .accessibilityIdentifier("messages.compose")
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if selecting {
                        Button("Read") {
                            model.markRead(threads: selected.map(\.thread))
                            finishSelecting()
                        }
                        .disabled(!selected.contains { $0.unread > 0 })
                        .accessibilityIdentifier("messages.read")
                        Spacer()
                        Text("\(selected.count) Selected").font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier("messages.selectedCount")
                        Spacer()
                        Button("Delete", role: .destructive) { confirmDeleteSelected = true }
                            .disabled(selected.isEmpty || !model.linkState.isConnected)
                            .accessibilityIdentifier("messages.delete")
                    }
                }
            }
            .navigationDestination(for: Int64.self) { ThreadView(thread: $0) }
            .sheet(isPresented: $composing, onDismiss: { composeTo = "" }) {
                ComposeView(initialTo: composeTo) { thread in
                    composing = false
                    if let thread { path = [thread] }
                }
                .environment(\.appModel, AppModel.shared).environment(\.router, Router.shared)
            }
            .onChangeCompat(of: router.openThread) { t in
                if let t { finishSelecting(); path = [t]; router.openThread = nil }
            }
            // "Send message" on a number inside a bubble: its conversation, or a new one.
            .onChangeCompat(of: router.composeTo) { n in
                guard let n else { return }
                router.composeTo = nil
                if let t = model.thread(for: n) { path = [t] } else { composeTo = n; path = []; composing = true }
            }
            // A notification tapped before this tab was ever shown sets the thread before we exist.
            .onAppear {
                if let t = router.openThread { path = [t]; router.openThread = nil }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-TetherDemoCompose") { composing = true }   // keyboard screenshots
                if ProcessInfo.processInfo.arguments.contains("-TetherDemoSelect") {   // selection screenshots
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { startSelecting(); selection = [2, 3] }
                }
                #endif
            }
            .linkStatus()
        }
    }

    private func searchHeader(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
            .padding(.top, 4)
    }

    /// Conversations whose contact name or number matches the search (one row each, never one per message).
    private var conversationHits: [Conversation] {
        model.conversations.filter {
            SearchText.matches(search, names: [model.displayName($0.address)], numbers: [$0.address])
        }
    }

    /// Messages whose text contains the search, newest first. One fold per message here; where the hit sits is only
    /// worked out for the rows drawn (MessageHitRow).
    private var messageHits: [Sms] {
        let q = SearchText.fold(search.trimmingCharacters(in: .whitespaces))
        return model.allSms.filter { SearchText.fold($0.body).contains(q) }
            .sorted { $0.date > $1.date }.prefix(200).map { $0 }
    }
}

/// A message found by search, as Messages lists one: who, when, and the text around the hit with the hit in bold.
private struct MessageHitRow: View {
    @Environment(\.appModel) private var model
    let sms: Sms
    let query: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(name: model.displayName(sms.addr), photo: model.photo(for: sms.addr), size: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.displayName(sms.addr)).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(shortTime(sms.date)).font(.subheadline).foregroundStyle(.secondary).fixedSize()
                }
                Text(snippet).font(.subheadline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var snippet: AttributedString {
        let plain = MessageText.plain(sms.body)
        guard let hit = SearchText.range(of: query, in: plain) else {
            var all = AttributedString(plain); all.foregroundColor = .secondary; return all
        }
        let (text, match) = SearchText.snippet(plain, around: hit)
        var out = AttributedString(String(text[..<match.lowerBound])); out.foregroundColor = .secondary
        var found = AttributedString(String(text[match])); found.foregroundColor = .primary
        found.font = .subheadline.weight(.semibold)
        var rest = AttributedString(String(text[match.upperBound...])); rest.foregroundColor = .secondary
        return out + found + rest
    }
}

struct ConversationRow: View {
    @Environment(\.appModel) private var model
    let conversation: Conversation

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(conversation.unread > 0 ? Color.blue : Color.clear)
                .frame(width: 8, height: 8)
            Avatar(name: model.displayName(conversation.address), photo: model.photo(for: conversation.address), size: 44)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.displayName(conversation.address))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    if model.isMuted(conversation.thread) {
                        Image(systemName: "moon.fill").font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Alerts hidden"))
                    }
                    if model.isBlocked(conversation.address) {
                        Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Blocked"))
                    }
                    Spacer(minLength: 4)
                    Text(shortTime(conversation.last.date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Text(MessageText.plain(conversation.last.body))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 14))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 80 }
    }
}

struct ThreadView: View {
    @Environment(\.appModel) private var model
    let thread: Int64
    @State private var sub: Int?
    @State private var confirmDelete = false
    @State private var confirmBlock = false
    /// Selecting messages (to delete, copy or forward several).
    @State private var showingAddressDetails = false
    @State private var selecting = false
    @State private var picked: Set<Int64> = []
    /// How many of the newest messages are drawn ([ThreadWindow]); "Show earlier messages" adds more.
    @State private var shownCount = ThreadWindow.page
    @State private var confirmDeletePicked = false
    @State private var selectingText: Sms?
    @State private var forwarding: ForwardDraft?
    /// The transcript follows its end until the user scrolls it (see onScrollGeometryChange).
    @State private var pinnedToEnd = true
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var address: String { model.messages(thread: thread).last?.addr ?? "" }

    /// The id of the transcript's end, below the last bubble and its status line.
    static let endID = "thread.end"
    /// Changes when the transcript's end changes: a text added or removed, the newest one replaced (a sent text's
    /// placeholder by the Android phone's row) or its state changing (sending, sent, not delivered).
    static func tailKey(_ messages: [Sms]) -> String {
        guard let last = messages.last else { return "0" }
        return "\(messages.count)-\(last.id)-\(last.box)"
    }

    /// One row of the transcript: the message plus what Messages derives from its neighbours.
    private struct Row: Identifiable {
        let message: Sms
        let header: String?      // centred day/time line above the bubble
        let tail: Bool           // last bubble of a run from the same side
        let status: String?      // under the newest outgoing bubble
        let failed: Bool
        var id: Int64 { message.id }
    }

    private func rows(_ msgs: [Sms]) -> [Row] {
        var out: [Row] = []
        let lastMine = msgs.last(where: { !$0.incoming })?.id
        for (i, m) in msgs.enumerated() {
            let prev = i > 0 ? msgs[i - 1] : nil
            let next = i + 1 < msgs.count ? msgs[i + 1] : nil
            let groupGap: Int64 = 60 * 60_000
            // A SIM change starts a new run even when the messages are close together.
            let sim = model.simName(m.sub)
            let simChanged = sim != nil && prev != nil && prev!.sub != m.sub
            let header = (prev == nil || m.date - prev!.date > groupGap || simChanged)
                ? transcriptTime(m.date) + (sim.map { " · \($0)" } ?? "") : nil
            let tail = next == nil || next!.incoming != m.incoming || next!.date - m.date > groupGap
            var status: String?
            if m.box == 5 { status = String(localized: "Not Delivered") }
            else if m.box == 4 || m.box == 6 { status = String(localized: "Sending…") }
            else if m.id == lastMine && !m.incoming { status = String(localized: "Sent as Text Message") }
            out.append(Row(message: m, header: header, tail: tail, status: status, failed: m.box == 5))
        }
        return out
    }

    private func startSelecting(_ id: Int64) {
        hideKeyboard()
        picked = [id]
        withAnimation { selecting = true }
    }

    private func finishSelecting() {
        picked = []
        withAnimation { selecting = false }
    }

    private func forward(_ messages: [Sms]) {
        hideKeyboard()
        forwarding = ForwardDraft(body: messages.joinedText)
        finishSelecting()
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        let msgs = model.messages(thread: thread)
        // Reaction texts show on the message they quote, not as bubbles of their own.
        let reacted = ReactedThread(msgs)
        let name = model.displayName(address)
        // In the transcript's order, of the bubbles shown (reaction texts folded into one are not); a message deleted
        // meanwhile is no longer selected.
        let shown = reacted.messages
        let chosen = shown.filter { picked.contains($0.id) }
        let allChosen = !shown.isEmpty && chosen.count == shown.count
        ScrollViewReader { proxy in
            ScrollView {
                // A plain stack of the newest messages, not a LazyVStack: with bubbles of very different heights the
                // lazy stack's estimated height put the bottom far past the real end, and long threads opened on a
                // blank screen until scrolled up (owner, 2026-12-01; the UI test's thread measured 388 screens).
                let all = rows(reacted.messages)
                let window = ThreadWindow.visible(all.count, shown: shownCount)
                VStack(spacing: 0) {
                    if window.lowerBound > 0 {
                        Button {
                            let first = all[window.lowerBound].message.id
                            pinnedToEnd = false
                            shownCount += ThreadWindow.page
                            DispatchQueue.main.async { proxy.scrollTo(first, anchor: .top) }
                        } label: {
                            Label("Show earlier messages", systemImage: "arrow.up.circle")
                                .font(.footnote.weight(.semibold))
                        }
                        .buttonStyle(.borderless)
                        .padding(.vertical, 10)
                        .accessibilityIdentifier("thread.earlier")
                    }
                    ForEach(all[window]) { r in
                        if let h = r.header {
                            Text(h).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 14).padding(.bottom, 6)
                        }
                        Bubble(message: r.message, tail: r.tail, reactions: reacted.reactions[r.message.id] ?? [],
                               reactionTexts: reacted.folded[r.message.id] ?? [],
                               onReact: { model.sendSms(to: address, body: $0, sub: sub) },
                               onSelectText: { hideKeyboard(); selectingText = r.message },
                               onForward: { forward([r.message]) },
                               onSelect: { startSelecting(r.message.id) })
                            .modifier(SelectableRow(id: r.message.id, selecting: selecting, picked: picked.contains(r.message.id), label: r.message.body) {
                                picked.formSymmetricDifference([r.message.id])
                            })
                            .padding(.bottom, r.tail ? 8 : 2)
                            .id(r.message.id)
                        if let st = r.status {
                            Text(st).font(.caption2.weight(r.failed ? .semibold : .regular))
                                .foregroundStyle(r.failed ? Color.red : Color.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.trailing, 6).padding(.top, -4).padding(.bottom, 8)
                        }
                    }
                    // The very end of the transcript, below the last status line ("Sending…", "Sent as Text Message"):
                    // scrolling to the last bubble left that line, and after a send the newest text, under the composer.
                    Color.clear.frame(height: 1).id(ThreadView.endID)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .accessibilityIdentifier("thread.transcript")
            // A solid edge under the composer: the messages end at the bar instead of showing through and below the
            // floating field (owner, 2026-12-18: "the input just comes up with the scroll").
            .scrollEdgeEffectStyle(.hard, for: .bottom)
            .defaultScrollAnchor(.bottom)
            .bottomAnchoredCompat(proxy, last: reacted.messages.isEmpty ? nil : ThreadView.endID)
            // The first position is taken before every bubble and the composer have their final sizes, and the
            // conversation opened with its newest message under the field (owner, 2026-12-18). Until the transcript is
            // touched, any change of its content, viewport or insets brings the end back above the composer.
            .onScrollGeometryChange(for: [CGFloat].self) { g in
                [g.contentSize.height, g.containerSize.height, g.contentInsets.bottom]
            } action: { _, _ in
                if pinnedToEnd { proxy.scrollTo(ThreadView.endID, anchor: .bottom) }
            }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { pinnedToEnd = false }
            }
            .scrollDismissesKeyboard(.interactively)
            // A new text, a sent text taking its place from the Android phone (same count, new id) or its status changing:
            // to the end, after the layout has the new rows.
            .onChangeCompat(of: ThreadView.tailKey(reacted.messages)) { _ in
                DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(ThreadView.endID, anchor: .bottom) } }
            }
            // The keyboard coming up (the composer focused) shortens the transcript: keep its end in view, as Messages does.
            .onChangeCompat(of: focused) { on in
                guard on else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { withAnimation { proxy.scrollTo(ThreadView.endID, anchor: .bottom) } }
            }
            .onChangeCompat(of: msgs.count) { _ in
                if model.appActive { model.markRead(thread: thread) }
                // A text from the other side on another SIM: the reply goes out on that one (see TextSim).
                let preferred = model.preferredSim(for: address)
                if preferred != sub { sub = preferred }
            }
        }
        // A bar, not an inset: the transcript scrolls on under the floating field with the system's edge blur, as in
        // Messages, instead of stopping at a solid band.
        .safeAreaBar(edge: .bottom) {
            if selecting { selectionBar(chosen) } else {
                ThreadComposer(address: address, focused: $focused,
                               sub: Binding(get: { sub }, set: { sub = $0; model.setPreferredSim($0, for: address) }))
            }
        }
        .navigationBarBackButtonHidden(selecting)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if selecting {
                    Button(allChosen ? LocalizedStringKey("Deselect All") : LocalizedStringKey("Select All")) {
                        picked = allChosen ? [] : Set(shown.map(\.id))
                    }
                }
            }
            ToolbarItem(placement: .principal) {
                if selecting {
                    Text("\(chosen.count) Selected").font(.headline)
                        .accessibilityIdentifier("thread.selectedCount")
                } else {
                    Button { showingAddressDetails = true } label: {
                        VStack(spacing: 1) {
                            Avatar(name: name, photo: model.photo(for: address), size: 36)
                            HStack(spacing: 2) {
                                Text(name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.forward")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .frame(maxWidth: 180)
                        }
                        .frame(maxWidth: 180)
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("thread.title")
                }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if selecting {
                    Button { finishSelecting() } label: { Text("Done").fontWeight(.semibold) }
                        .accessibilityIdentifier("thread.done")
                } else {
                    Button { model.call(address, rememberedFor: address) } label: { Image(systemName: "phone") }
                        .disabled(!model.linkState.isConnected || address.isEmpty)
                        .accessibilityIdentifier("thread.call")
                    Menu {
                        let muted = model.isMuted(thread)
                        Color.clear.frame(width: 0, height: 0).onAppear { focused = false }
                        Button { model.setMuted(thread, !muted) } label: {
                            Label(muted ? "Show Alerts" : "Hide Alerts", systemImage: muted ? "bell" : "bell.slash")
                        }
                        if model.isBlocked(address) {
                            Button { model.setBlocked(address, false) } label: { Label("Unblock this Caller", systemImage: "hand.raised.slash") }
                        } else {
                            Button(role: .destructive) { confirmBlock = true } label: { Label("Block this Caller", systemImage: "hand.raised") }
                        }
                        Button(role: .destructive) { confirmDelete = true } label: { Label("Delete Conversation", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .disabled(!model.linkState.isConnected || address.isEmpty)
                    .accessibilityIdentifier("thread.menu")
                }
            }
        }
        .confirmationDialog("\(chosen.count) Selected", isPresented: $confirmDeletePicked, titleVisibility: .visible) {
            Button(chosen.count == 1 ? LocalizedStringKey("Delete Message") : LocalizedStringKey("Delete \(chosen.count) Messages"),
                   role: .destructive) {
                // The reactions on a deleted message go with it (they would come back as texts of their own).
                model.deleteMessages(chosen.flatMap { [$0.id] + (reacted.folded[$0.id] ?? []) })
                finishSelecting()
            }
        } message: {
            Text(chosen.count == 1 ? LocalizedStringKey("This message will be deleted from your Android phone and all your devices.")
                 : LocalizedStringKey("These messages will be deleted from your Android phone and all your devices."))
        }
        .sheet(item: $selectingText) { SelectTextView(text: $0.body) }
        .sheet(isPresented: $showingAddressDetails) {
            NavigationStack {
                Group {
                    if let contact = model.contact(for: address) {
                        ContactDetailView(contact: contact)
                    } else {
                        NumberDetailsView(number: address)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingAddressDetails = false }
                    }
                }
            }
        }
        .sheet(item: $forwarding) { draft in
            ComposeView(initialBody: draft.body) { sentTo in
                forwarding = nil
                if let sentTo { Router.shared.open(thread: sentTo) }
            }
            .environment(\.appModel, AppModel.shared).environment(\.router, Router.shared)
        }
        .confirmationDialog(name, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Conversation", role: .destructive) { model.deleteConversation(thread); dismiss() }
        } message: {
            Text("This conversation will be deleted from your Android phone and all your devices.")
        }
        .confirmationDialog(name, isPresented: $confirmBlock, titleVisibility: .visible) {
            Button("Block Contact", role: .destructive) { model.setBlocked(address, true) }
        } message: {
            Text("You will not receive phone calls or messages from people on the block list.")
        }
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-TetherDemoFocus") {   // keyboard screenshots
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { focused = true }
            }
            #endif
            #if DEBUG
            let demo = ProcessInfo.processInfo.arguments
            if demo.contains("-TetherDemoSelectMessages") || demo.contains("-TetherDemoSelectText") {   // screenshots
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let shown = model.messages(thread: thread)
                    if demo.contains("-TetherDemoSelectText") { selectingText = shown.last }
                    else if let first = shown.first { startSelecting(first.id); picked.formUnion(shown.suffix(2).map(\.id)) }
                }
            }
            #endif
            model.openThread = thread
            model.markRead(thread: thread)
            sub = model.preferredSim(for: address)
        }
        .onDisappear {
            // The view that replaced this one (the real thread after a first text) may already have set its own.
            if model.openThread == thread { model.openThread = nil }
        }
    }

    private func selectionBar(_ chosen: [Sms]) -> some View {
        HStack {
            Button(role: .destructive) { confirmDeletePicked = true } label: { Label("Delete", systemImage: "trash") }
                // Texts on the Android phone can only be deleted while it is linked.
                .disabled(chosen.isEmpty || (!model.linkState.isConnected && chosen.contains { $0.id > 0 }))
                .accessibilityIdentifier("thread.selection.delete")
            Spacer()
            Button {
                UIPasteboard.general.string = chosen.joinedText
                model.flash(String(localized: "Copied"))
                finishSelecting()
            } label: { Label("Copy", systemImage: "doc.on.doc") }
                .disabled(chosen.isEmpty)
                .accessibilityIdentifier("thread.selection.copy")
            Spacer()
            Button { forward(chosen) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                .disabled(chosen.isEmpty)
                .accessibilityIdentifier("thread.selection.forward")
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .padding(.horizontal, 28).padding(.vertical, 12)
        .background(.bar)
    }

}

/// "Today 13:20" / "Yesterday 09:05" / "Mon 13:20" / "12 Nov 2026 at 13:20", as Messages writes it.
func transcriptTime(_ ms: Int64) -> String {
    let d = Date(millis: ms)
    let cal = Calendar.current
    let time = d.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(d) { return String(localized: "Today") + " " + time }
    if cal.isDateInYesterday(d) { return String(localized: "Yesterday") + " " + time }
    if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: .now)).day, days < 7 {
        return d.formatted(.dateTime.weekday(.abbreviated)) + " " + time
    }
    return d.formatted(.dateTime.day().month(.abbreviated).year()) + " " + time
}

/// Message bubble outline: a rounded rectangle, with the small tail Messages draws on the last bubble of a run.
struct BubbleShape: Shape {
    var mine: Bool
    var tail: Bool

    func path(in rect: CGRect) -> Path {
        let r: CGFloat = min(18, rect.height / 2)
        var p = Path(roundedRect: rect, cornerRadius: r, style: .continuous)
        if tail {
            // Drawn for the trailing (outgoing) side, then mirrored for incoming bubbles.
            var t = Path()
            let x = rect.maxX, y = rect.maxY
            t.move(to: CGPoint(x: x - r, y: y))
            t.addLine(to: CGPoint(x: x - 4, y: y))
            t.addQuadCurve(to: CGPoint(x: x + 6, y: y), control: CGPoint(x: x + 1, y: y + 0.5))
            t.addQuadCurve(to: CGPoint(x: x, y: y - 9), control: CGPoint(x: x + 0.5, y: y - 2))
            t.addLine(to: CGPoint(x: x, y: y - r))
            t.closeSubpath()
            if !mine {
                t = t.applying(CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1))
            }
            if #available(iOS 17, *) { p = p.union(t) } else { p = Path(p.cgPath.union(t.cgPath)) }   // not addPath: opposite winding would punch a notch where the two overlap
        }
        return p
    }
}

struct Bubble: View {
    @Environment(\.layoutDirection) private var direction
    @Environment(\.appModel) private var model
    let message: Sms
    var tail = true
    var reactions: [ReactionMark] = []
    /// The ids of the reaction texts shown as `reactions`: deleted with this message.
    var reactionTexts: [Int64] = []
    /// Sends a reaction text to the other side.
    var onReact: (String) -> Void = { _ in }
    var onSelectText: () -> Void = {}
    var onForward: () -> Void = {}
    var onSelect: () -> Void = {}
    @State private var phone: String?
    @State private var confirmDelete = false
    @State private var reactionBar = false
    @State private var pendingReaction: PendingReaction?

    /// A reaction chosen and waiting for the user's go-ahead: it goes out as a text, which the carrier charges.
    private struct PendingReaction {
        let text: String
        let preview: String
    }

    /// Only texts that reached or left the Android phone can be quoted.
    private var canReact: Bool { (message.box == 1 || message.box == 2) && !message.addr.isEmpty && !quotable.isEmpty }
    private var quotable: String { message.body.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func choose(_ tapback: Tapback) {
        // Choosing your current reaction again takes it back, as in Messages.
        let removing = reactions.contains { $0.mine && $0.emoji == tapback.emoji }
        let short = quotable.count > 40 ? String(quotable.prefix(40)) + "…" : quotable
        pendingReaction = PendingReaction(text: tapback.text(on: quotable, removing: removing),
                                          // An isolate, so the English wording reads as one piece inside the Persian sentence.
                                          preview: "\u{2068}" + tapback.text(on: short, removing: removing) + "\u{2069}")
        withAnimation { reactionBar = false }
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        let mine = !message.incoming
        // The shape is drawn in left-to-right coordinates; in right-to-left layouts the sides swap.
        let onRight = (direction == .leftToRight) == mine
        let rich = RichTextCache.shared.entry(for: message, mine: mine)
        VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
            if reactionBar {
                ReactionBar(current: reactions.first { $0.mine }?.emoji, pick: choose)
                    .transition(.scale.combined(with: .opacity))
            }
            HStack(spacing: 0) {
                if mine { Spacer(minLength: 60) }
                Text(rich.text)
                    .font(.body)
                    // The text's own direction (Persian / English) decides its alignment, whatever the app language.
                    .environment(\.layoutDirection, rich.parsed.rightToLeft ? .rightToLeft : .leftToRight)
                    .multilineTextAlignment(.leading)
                    .tint(mine ? .white : Color("AccentColor"))
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .foregroundStyle(mine ? .white : .primary)
                    .background(mine ? Color.green : Color(.secondarySystemBackground), in: BubbleShape(mine: onRight, tail: tail))
                    .contentShape(.contextMenuPreview, BubbleShape(mine: onRight, tail: false))
                    .environment(\.openURL, OpenURLAction { url in handle(url) })
                    // Double tap, as in Messages; simultaneous so links in the bubble keep working.
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        if canReact { hideKeyboard(); withAnimation { reactionBar.toggle() } }
                    })
                    .contextMenu { menu(rich.parsed) }
                    .accessibilityIdentifier("bubble.\(message.id)")
                    .overlay(alignment: mine ? .topLeading : .topTrailing) {
                        if !reactions.isEmpty {
                            ReactionBadge(reactions: reactions).offset(x: mine ? -10 : 10, y: -14)
                        }
                    }
                if message.box == 5 {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).padding(.leading, 6)
                }
                if !mine { Spacer(minLength: 60) }
            }
            // One-time code: a one-tap copy button under the bubble, as Messages does.
            if message.incoming, let code = rich.parsed.code {
                Button { copy(code) } label: {
                    Label("Copy code \(code)", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, reactions.isEmpty ? 0 : 14)
        .confirmationDialog("Send as a text message?",
                            isPresented: Binding(get: { pendingReaction != nil }, set: { if !$0 { pendingReaction = nil } }),
                            titleVisibility: .visible) {
            if let p = pendingReaction {
                Button("Send") { onReact(p.text) }
            }
        } message: {
            if let p = pendingReaction {
                Text("SMS has no reactions, so this sends the text \(p.preview). It takes about \(SmsLength.parts(p.text)) SMS.")
            }
        }
        #if DEBUG
        .onAppear {   // screenshots
            let args = ProcessInfo.processInfo.arguments
            guard message.body == "We booked the table for 7:30" else { return }
            if args.contains("-TetherDemoReactionBar") { reactionBar = true }
            if args.contains("-TetherDemoReactionConfirm") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { choose(.love) }
            }
        }
        #endif
        .confirmationDialog("Delete Message", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Message", role: .destructive) { model.deleteMessages([message.id] + reactionTexts) }
        } message: {
            Text("This message will be deleted from your Android phone and all your devices.")
        }
        .confirmationDialog(phone ?? "", isPresented: Binding(get: { phone != nil }, set: { if !$0 { phone = nil } }),
                            titleVisibility: .visible) {
            if let n = phone {
                Button("Call \(n)") { model.call(n, rememberedFor: message.addr) }
                Button("Send message") { Router.shared.compose(to: n) }
                Button("Copy") { UIPasteboard.general.string = n; model.flash(String(localized: "Copied")) }
            }
        }
    }

    private func copy(_ code: String) {
        UIPasteboard.general.string = code
        model.flash(String(localized: "Code \(code) copied"))
    }

    private func handle(_ url: URL) -> OpenURLAction.Result {
        switch RichTextAction(url) {
        case .copyCode(let c): copy(c); return .handled
        case .phone(let n): hideKeyboard(); phone = n; return .handled
        case .system(let u): return .systemAction(u)
        }
    }

    @ViewBuilder private func menu(_ p: ParsedMessage) -> some View {
        Button { UIPasteboard.general.string = message.body } label: { Label("Copy", systemImage: "doc.on.doc") }
            .onAppear { hideKeyboard() }
        if canReact {
            Button { withAnimation { reactionBar = true } } label: { Label("React", systemImage: "face.smiling") }
        }
        Button(action: onSelectText) { Label("Select Text", systemImage: "character.cursor.ibeam") }
        Button(action: onForward) { Label("Forward", systemImage: "arrowshape.turn.up.right") }
        Button(action: onSelect) { Label("Select", systemImage: "checkmark.circle") }
        ForEach(Array(p.entities.enumerated()), id: \.offset) { _, e in
            switch e.kind {
            case .code(let c):
                Button { copy(c) } label: { Label("Copy code \(c)", systemImage: "number") }
            case .link(let url):
                Button { UIPasteboard.general.url = url } label: { Label("Copy link", systemImage: "link") }
                ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
            case .phone(let n):
                Button { model.call(n, rememberedFor: message.addr) } label: { Label("Call \(n)", systemImage: "phone") }
                Button { UIPasteboard.general.string = n } label: { Label("Copy \(n)", systemImage: "doc.on.doc") }
            case .email(let a):
                Button { UIPasteboard.general.string = a } label: { Label("Copy \(a)", systemImage: "envelope") }
            case .address:
                EmptyView()
            }
        }
        Divider()
        Button(role: .destructive) { hideKeyboard(); confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
        Text(Date(millis: message.date).formatted(date: .abbreviated, time: .shortened))
    }
}

/// A transcript row while messages are being selected: a check circle at its start; a tap anywhere on it toggles.
private struct SelectableRow: ViewModifier {
    let id: Int64
    let selecting: Bool
    let picked: Bool
    let label: String
    let toggle: () -> Void

    func body(content: Content) -> some View {
        HStack(spacing: 8) {
            if selecting {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(picked ? Color("AccentColor") : Color.secondary)
            }
            content.allowsHitTesting(!selecting)
        }
        .overlay {
            if selecting {
                Button(action: toggle) { Color.clear.contentShape(Rectangle()) }
                    .accessibilityLabel(Text(verbatim: label))
                    .accessibilityIdentifier("pick.\(id)")
                    .accessibilityAddTraits(picked ? .isSelected : [])
            }
        }
    }
}

/// "Select Text" on a bubble: the message in a read-only text view, where the system's selection handles choose any
/// part to copy. (SwiftUI's `textSelection` only takes the whole text on the older iOS versions the app supports.)
struct SelectTextView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                SelectableText(text: text)
                Text("Hold a word, then drag the handles to choose part of the text.")
                    .font(.footnote).foregroundStyle(.secondary).padding([.horizontal, .bottom])
            }
            .navigationTitle("Select Text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SelectableText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard view.text != text else { return }   // setting it again would drop the selection
        let paragraph = NSMutableParagraphStyle()
        // The text's own direction (Persian / English), as in its bubble.
        paragraph.baseWritingDirection = MessageText.parse(text).rightToLeft ? .rightToLeft : .leftToRight
        view.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label, .paragraphStyle: paragraph])
    }
}

/// Text on its way into a new message.
private struct ForwardDraft: Identifiable {
    let id = UUID()
    let body: String
}

extension Array where Element == Sms {
    /// Several messages as one text (Copy and Forward of a selection), one after the other.
    var joinedText: String { map(\.body).joined(separator: "\n") }
}

/// The six Tapback reactions, above a bubble.
private struct ReactionBar: View {
    let current: String?
    let pick: (Tapback) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Tapback.allCases, id: \.self) { t in
                Button { pick(t) } label: {
                    Text(verbatim: t.emoji).font(.title2).frame(width: 42, height: 40)
                        .background(current == t.emoji ? Color("AccentColor").opacity(0.35) : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(current == t.emoji ? .isSelected : [])
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(Color(.secondarySystemBackground), in: Capsule())
    }
}

/// The reactions on a bubble, at its top corner; dimmed while their text is being sent.
private struct ReactionBadge: View {
    let reactions: [ReactionMark]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(reactions.enumerated()), id: \.offset) { _, r in
                Text(verbatim: r.emoji).font(.footnote).opacity(r.sending ? 0.5 : 1)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color(.systemGray4), in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.systemBackground), lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Reactions: \(reactions.map(\.emoji).joined(separator: " "))"))
    }
}

private struct MessageInputBar: View {
    @Environment(\.appModel) private var model
    let address: String
    @Binding var text: String
    @Binding var sub: Int?
    var focused: FocusState<Bool>.Binding
    let fieldIdentifier: String
    let onSend: () -> Void
    /// The Send circle; the field's one-line height is this plus `inset` above and below, so the circle sits in the
    /// middle of a one-line field and at its bottom corner once the text wraps (as in Messages).
    @ScaledMetric(relativeTo: .body) private var sendSize: CGFloat = 30
    private let inset: CGFloat = 4

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSend: Bool { hasText && model.linkState.isConnected && !address.isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            SimPicker(sub: $sub, height: sendSize + 2 * inset)
            HStack(alignment: .bottom, spacing: 0) {
                TextField("Text Message · SMS", text: $text, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...6)
                    .focused(focused)
                    .accessibilityIdentifier(fieldIdentifier)
                    .padding(.leading, 14).padding(.trailing, hasText ? 6 : 14)
                    .padding(.vertical, 6)
                    .frame(minHeight: sendSize + 2 * inset)
                if hasText {
                    Button(action: onSend) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: sendSize * 0.5, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: sendSize, height: sendSize)
                            .background(canSend ? Color.green : Color(.systemGray3), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .padding(inset)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                    .accessibilityLabel(Text("Send"))
                    .accessibilityIdentifier(fieldIdentifier == "thread.composer" ? "thread.send" : "compose.send")
                }
            }
            .animation(.snappy(duration: 0.2), value: hasText)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: (sendSize + 2 * inset) / 2))
        }
        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 8)
    }
}

struct ComposeView: View {
    @Environment(\.appModel) private var model
    var initialTo = ""
    var initialBody = ""
    let done: (Int64?) -> Void
    @State private var to = ""
    @State private var text = ""
    @State private var sub: Int?
    /// The SIM button was used here: the number typed afterwards no longer changes the SIM.
    @State private var simPicked = false
    /// The recipient was picked (a suggestion, or a number given on opening that belongs to a contact): shown as a
    /// name chip, as Messages shows a picked recipient, until it is tapped to change it.
    @State private var picked = false
    @FocusState private var toFocused: Bool
    @FocusState private var messageFocused: Bool

    private var canSend: Bool {
        !to.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.linkState.isConnected
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            VStack(spacing: 0) {
                recipientRow
                Divider().padding(.leading, 16)
                if !picked && !to.isEmpty {
                    List(suggestions) { s in
                        Button { pick(s.number) } label: { SuggestionRow(suggestion: s) }
                            .accessibilityIdentifier("compose.suggestion.\(s.number)")
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.interactively)
                } else {
                    Spacer(minLength: 0)
                }
            }
            .safeAreaBar(edge: .bottom) {
                MessageInputBar(
                    address: to,
                    text: $text,
                    sub: Binding(get: { sub }, set: { sub = $0; simPicked = true }),
                    focused: $messageFocused,
                    fieldIdentifier: "compose.body",
                    onSend: send
                )
            }
            .onChangeCompat(of: to) { n in
                if !simPicked { sub = model.preferredSim(for: n) }
            }
            .navigationTitle("New message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done(nil) } }
            }
            .onAppear {
                if to.isEmpty { to = initialTo }
                picked = !to.isEmpty && model.name(for: to) != nil
                sub = model.preferredSim(for: to)
                if text.isEmpty { text = initialBody }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if to.isEmpty { toFocused = true } else { messageFocused = true }
                }
            }
        }
    }

    /// "To:" and the recipient: a name chip once one is picked, else the field typed into.
    private var recipientRow: some View {
        HStack(spacing: 8) {
            Text("To:").foregroundStyle(.secondary)
            if picked {
                Button {
                    picked = false
                    to = ""
                    toFocused = true
                } label: {
                    Text(model.name(for: to) ?? model.formatted(to))
                        .font(.body)
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("compose.recipient")
                .accessibilityHint(Text("Tap to change the recipient"))
                Spacer(minLength: 0)
            } else {
                TextField("", text: $to)
                    .keyboardType(.namePhonePad)
                    .textContentType(.telephoneNumber)
                    .autocorrectionDisabled()
                    .focused($toFocused)
                    .accessibilityIdentifier("compose.to")
                    .submitLabel(.next)
                    .onSubmit { toFocused = false; messageFocused = true }
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
    }

    private func pick(_ number: String) {
        to = number
        picked = true
        toFocused = false
        messageFocused = true
    }

    private func send() {
        guard canSend else { return }
        model.sendSms(to: to, body: text, sub: sub)
        // The conversation keeps the SIM this first text used, as one chosen in the conversation does.
        if simPicked { model.setPreferredSim(sub, for: to) }
        done(model.thread(for: to))
    }

    /// Each phone of every contact whose name or number matches what is typed (Persian letter variants and any number
    /// notation match, as everywhere else in the app); at most 30.
    private var suggestions: [ComposeSuggestion] {
        var out: [ComposeSuggestion] = []
        for c in model.contacts where SearchText.matches(to, names: [c.name], numbers: c.phones.map(\.n)) {
            for p in c.phones { out.append(ComposeSuggestion(name: c.name, phone: p)) }
            if out.count >= 30 { break }
        }
        return out
    }
}

struct ComposeSuggestion: Identifiable {
    let name: String
    let phone: Phone
    var number: String { phone.n }
    var id: String { name + "\u{1F}" + phone.n }
}

/// A contact offered while typing a recipient: photo, name, and which of their numbers.
private struct SuggestionRow: View {
    @Environment(\.appModel) private var model
    let suggestion: ComposeSuggestion

    var body: some View {
        HStack(spacing: 12) {
            Avatar(name: suggestion.name, photo: model.photo(for: suggestion.number), size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(suggestion.name).font(.body).foregroundStyle(.primary).lineLimit(1)
                (label + Text(verbatim: "  ") + Text(verbatim: model.formatted(suggestion.number)))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var label: Text {
        if let l = suggestion.phone.label, !l.trimmingCharacters(in: .whitespaces).isEmpty { return Text(verbatim: l) }
        return Text(LocalizedStringKey(suggestion.phone.type.capitalized))
    }
}

/// Which messages of a conversation are drawn: the newest [page], and [page] more per "Show earlier messages".
enum ThreadWindow {
    static let page = 150
    /// The range of rows (oldest first) to draw out of [count], given how many are [shown].
    static func visible(_ count: Int, shown: Int) -> Range<Int> { max(0, count - max(shown, page))..<count }
}

/// The conversation's text field and Send button, with the typed text as its own state: typed into the conversation
/// view itself, every keystroke rebuilt and measured up to 150 bubbles, and the transcript jittered while typing (#78).
/// The draft is kept per address while the field is away (another screen, selecting) and restored when it comes back.
struct ThreadComposer: View {
    @Environment(\.appModel) private var model
    let address: String
    var focused: FocusState<Bool>.Binding
    @Binding var sub: Int?
    @State private var text = ""

    var body: some View { bodyContent }

    private var bodyContent: some View {
        MessageInputBar(
            address: address,
            text: $text,
            sub: $sub,
            focused: focused,
            fieldIdentifier: "thread.composer"
        ) {
            model.sendSms(to: address, body: text, sub: sub)
            text = ""
        }
        .onAppear { text = model.draft(for: address) }
        .onDisappear { model.setDraft(text, for: address) }
    }
}
