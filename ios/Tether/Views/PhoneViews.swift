import SwiftUI
import TetherCore

struct RecentsView: View {
    @Environment(\.appModel) private var model
    @State private var missedOnly = false
    @State private var search = ""
    @State private var blocking: String?
    @State private var clearing = false
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<Int64> = []
    @State private var detailsNumber = ""
    @State private var showingNumberDetails = false
    @State private var contactToOpen: Contact?
    private var selecting: Bool { editMode.isEditing }
    private var selectedGroups: [RecentCallsGroup] { entries.filter { selection.contains($0.id) } }

    /// Calls back on the SIM the call used (as Phone does); an entry without one goes by Link › SIM for calls.
    private func callBack(_ e: CallEntry) {
        if let sub = e.sub { model.dial(e.num, sub: sub) } else { model.call(e.num) }
    }

    /// A tap on a call: the contact's card when the number is saved, else Number Details (calling is the phone button).
    private func openDetails(_ number: String) {
        if let contact = model.contact(for: number) {
            contactToOpen = contact
        } else {
            detailsNumber = number
            showingNumberDetails = true
        }
    }

    private func message(_ num: String) {
        Router.shared.tab = .messages
        if let t = model.thread(for: num) { Router.shared.openThread = t } else { Router.shared.compose(to: num) }
    }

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

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            // Selection only in Edit: outside it a touch that missed the row's buttons selected the row (grey) for good.
            List(selection: Binding(get: { selecting ? selection : [] }, set: { if selecting { selection = $0 } })) {
                if search.isEmpty && !selecting && !model.favourites.isEmpty {
                    Section("Favourites") {
                        ScrollView(.horizontal) {
                            HStack(alignment: .top, spacing: 16) {
                                ForEach(model.favourites) { contact in
                                    FavouriteTile(contact: contact) { contactToOpen = $0 }
                                }
                            }
                            .padding(.horizontal, 4)
                            .padding(.vertical, 8)
                        }
                        .scrollIndicators(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .accessibilityIdentifier("recents.favourites")
                    }
                }
                Section {
                    ForEach(entries) { group in
                        Group {
                            if selecting {
                                rowContent(group)
                                    .tag(group.id)
                                    .accessibilityIdentifier("recent.\(group.id)")
                            } else {
                                HStack(spacing: 8) {
                                    Button { openDetails(group.number) } label: { rowContent(group) }
                                        .buttonStyle(.plain)
                                        .accessibilityIdentifier("recent.\(group.id)")
                                    Button { callBack(group.newest) } label: {
                                        Image(systemName: "phone.fill")
                                            .font(.body)
                                            .frame(width: 36, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.borderless)
                                    .tint(Color.accentColor)
                                    .accessibilityLabel(Text("Call"))
                                    .accessibilityIdentifier("recent.call.\(group.id)")
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            // Like Phone: a swipe deletes the entire grouped row at once.
                            Button(role: .destructive) { model.deleteRecents(group.calls.map(\.id)) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button { message(group.number) } label: { Label("Message", systemImage: "message") }
                                .tint(.teal)
                        }
                        .contextMenu {
                            Button { callBack(group.newest) } label: { Label("Call", systemImage: "phone") }
                            Button { message(group.number) } label: { Label("Message", systemImage: "message") }
                            Button { UIPasteboard.general.string = group.number } label: { Label("Copy", systemImage: "doc.on.doc") }
                            if model.isBlocked(group.number) {
                                Button { model.setBlocked(group.number, false) } label: {
                                    Label("Unblock this Caller", systemImage: "hand.raised.slash")
                                }
                            } else {
                                Button(role: .destructive) { blocking = group.number } label: {
                                    Label("Block this Caller", systemImage: "hand.raised")
                                }
                            }
                            Button(role: .destructive) { model.deleteRecents(group.calls.map(\.id)) } label: {
                                Label("Delete from Recents", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .accessibilityIdentifier("recents.list")
            .environment(\.editMode, $editMode)
            .searchable(text: $search, prompt: Text("Search name or number"))
            .scrollDismissesKeyboard(.immediately)
            .refreshable { model.requestSync() }
            .navigationTitle("Recents")
            .navigationBarTitleDisplayMode(.large)
            .onAppear { model.markRecentsSeen() }
            // Seen only while the user can see it: a call missed in the background keeps its badge.
            .onChangeCompat(of: model.recents.first?.id) { _ in if Router.shared.tab == .recents && model.appActive { model.markRecentsSeen() } }
            .onChangeCompat(of: model.appActive) { on in if on && Router.shared.tab == .recents { model.markRecentsSeen() } }
            .overlay {
                if !search.isEmpty && entries.isEmpty { EmptyStateView(searchText: search) }
            }
            .overlay {
                if model.recents.isEmpty { EmptyStateView("No recent calls", systemImage: "clock") }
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
                    if selecting {
                        Button("Clear") { clearing = true }
                            .disabled(model.recents.isEmpty || !model.linkState.isConnected)
                            .accessibilityIdentifier("recents.clear")
                    } else {
                        Button("Edit") { startSelecting() }
                            .disabled(model.recents.isEmpty)
                            .accessibilityIdentifier("recents.edit")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if selecting {
                        Button("Done") { finishSelecting() }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("recents.done")
                    } else {
                        Menu {
                            Button { missedOnly = false } label: {
                                if missedOnly { Text("All") } else { Label("All", systemImage: "checkmark") }
                            }
                            Button { missedOnly = true } label: {
                                if missedOnly { Label("Missed", systemImage: "checkmark") } else { Text("Missed") }
                            }
                        } label: {
                            Image(systemName: "line.3.horizontal.decrease")
                        }
                        .accessibilityLabel(Text("Filter"))
                        .accessibilityIdentifier("recents.filter")
                    }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if selecting {
                        Button("Delete", role: .destructive) {
                            model.deleteRecents(selectedGroups.flatMap { $0.calls.map(\.id) })
                            finishSelecting()
                        }
                        .disabled(selectedGroups.isEmpty || !model.linkState.isConnected)
                        .accessibilityIdentifier("recents.delete")
                    }
                }
            }
            // As in Phone: the tab bar gives way to Edit's bottom bar (Delete sat under it, out of reach).
            .toolbar(selecting ? .hidden : .automatic, for: .tabBar)
            .navigationDestination(isPresented: $showingNumberDetails) {
                NumberDetailsView(number: detailsNumber)
            }
            .navigationDestination(item: $contactToOpen) {
                ContactDetailView(contact: $0)
            }
            .linkStatus()
        }
    }

    private var entries: [RecentCallsGroup] {
        let groups = model.groupedRecents
        let filtered = groups.filter { group in
            if missedOnly && !group.isMissed { return false }
            guard !search.isEmpty else { return true }
            let names = group.calls.flatMap { entry in
                [(model.useAndroidNames ? entry.name : nil) ?? "", model.name(for: entry.num) ?? ""]
            }
            return SearchText.matches(search, names: names, numbers: group.calls.map(\.num))
        }
        return Array(filtered.prefix(500))
    }

    private func rowContent(_ group: RecentCallsGroup) -> some View {
        let entry = group.newest
        let name = model.contact(for: group.number)?.name
            ?? ((model.useAndroidNames ? entry.name : nil) ?? model.displayName(group.number))
        let title = name + (group.calls.count > 1 ? " (\(group.calls.count))" : "")
        let sim = model.simName(entry.sub)
        return HStack(spacing: 10) {
            Avatar(name: name, photo: model.photo(for: group.number), size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(group.isMissed ? .red : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    if let phone = matchingPhone(for: group.number) {
                        phoneLabel(phone)
                            .fixedSize(horizontal: true, vertical: false)
                        if sim != nil {
                            Text("·").fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    if let sim {
                        Text(verbatim: sim)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .layoutPriority(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 4)
            Text(shortTime(entry.date))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func matchingPhone(for number: String) -> Phone? {
        guard let contact = model.contact(for: number) else { return nil }
        let key = PhoneNumber.matchKey(number)
        return contact.phones.first { PhoneNumber.matchKey($0.n) == key }
    }

    @ViewBuilder private func phoneLabel(_ phone: Phone) -> some View {
        if let custom = phone.label?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            Text(verbatim: custom)
        } else {
            Text(LocalizedStringKey(phone.type.capitalized))
        }
    }
}

private struct FavouriteTile: View {
    @Environment(\.appModel) private var model
    let contact: Contact
    let openContact: (Contact) -> Void

    private var defaultPhone: Phone? { contact.phones.first }
    private var firstName: String {
        String(contact.name.split(whereSeparator: { $0.isWhitespace }).first ?? Substring(contact.name))
    }

    var body: some View {
        Button {
            if let phone = defaultPhone { model.call(phone.n, rememberedFor: phone.n) }
        } label: {
            VStack(spacing: 4) {
                Avatar(name: contact.name, photo: contact.photo, size: 64)
                Text(firstName)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(width: 72)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(defaultPhone == nil)
        .accessibilityIdentifier("recents.favourite.\(contact.id)")
        .contextMenu {
            Button {
                if let phone = defaultPhone { model.call(phone.n, rememberedFor: phone.n) }
            } label: {
                Label("Call", systemImage: "phone")
            }
            .disabled(defaultPhone == nil)
            Button {
                if let phone = defaultPhone {
                    Router.shared.tab = .messages
                    if let thread = model.thread(for: phone.n) { Router.shared.openThread = thread }
                    else { Router.shared.compose(to: phone.n) }
                }
            } label: {
                Label("Message", systemImage: "message")
            }
            .disabled(defaultPhone == nil)
            Button { openContact(contact) } label: {
                Label("Open Contact", systemImage: "person.crop.circle")
            }
        }
    }
}

struct KeypadView: View {
    @Environment(\.appModel) private var model
    @Environment(\.router) private var router
    @State private var number = ""
    @State private var longPressedZero = false
    @State private var sub: Int?
    @State private var contactToOpen: Contact?
    @State private var addingNumber = false
    private let keys: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        let matchedContact = number.isEmpty ? nil : model.contact(for: number)
        let canAddNumber = matchedContact == nil && !number.isEmpty
            && !number.contains("*") && !number.contains("#") && !PhoneNumber.digits(number).isEmpty
        NavigationStack {
            VStack(spacing: 18) {
            Spacer()
            Text(number.isEmpty ? " " : model.formatted(number))
                .font(.largeTitle.monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.5)
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityIdentifier("keypad.number")
                .contextMenu {
                    Button { if let s = UIPasteboard.general.string { number = PhoneNumber.digits(s) } } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                }
            if let contact = matchedContact {
                Button { contactToOpen = contact } label: {
                    Text(contact.name).font(.subheadline).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("keypad.contact")
            } else if canAddNumber {
                Button("Add Number") { addingNumber = true }
                    .font(.subheadline)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("keypad.addNumber")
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
            .navigationDestination(item: $contactToOpen) {
                ContactDetailView(contact: $0)
            }
            .sheet(isPresented: $addingNumber) {
                if model.contactsSource == .iphone {
                    AppleContactEditor(identifier: nil, initialPhoneNumber: number)
                } else {
                    AddContactView(initialPhoneNumber: number)
                        .environment(\.appModel, AppModel.shared)
                        .environment(\.router, Router.shared)
                }
            }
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

struct NumberDetailsView: View {
    @Environment(\.appModel) private var model
    let number: String
    @State private var confirmingBlock = false
    @State private var creatingContact = false

    private var contact: Contact? { model.contact(for: number) }
    private var history: [CallEntry] {
        let key = PhoneNumber.matchKey(number)
        guard !key.isEmpty else { return [] }
        return model.recents
            .filter { PhoneNumber.matchKey($0.num) == key }
            .sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }
    private var isBlocked: Bool { model.isBlocked(number) }
    private var title: String {
        contact?.name ?? (number.isEmpty ? String(localized: "Unknown") : model.formatted(number))
    }

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Avatar(name: title, photo: contact?.photo ?? model.photo(for: number), size: 96)
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                    if let phone = matchingPhone {
                        phoneLabel(phone).font(.subheadline).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button {
                            Router.shared.tab = .messages
                            if let thread = model.thread(for: number) { Router.shared.openThread = thread }
                            else { Router.shared.compose(to: number) }
                        } label: {
                            Label("Message", systemImage: "message.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("numberDetails.message")
                        Button {
                            model.call(number, rememberedFor: number)
                        } label: {
                            Label("Call", systemImage: "phone.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("numberDetails.call")
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            if !history.isEmpty {
                Section("Call History") {
                    ForEach(history) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(callType(entry.type)).font(.body)
                                Spacer()
                                Text(Date(millis: entry.date).formatted(date: .abbreviated, time: .shortened))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 5) {
                                if entry.dur > 0 {
                                    Text(Duration.seconds(entry.dur).formatted(.time(pattern: .minuteSecond)))
                                }
                                if let sim = model.simName(entry.sub) {
                                    if entry.dur > 0 { Text("·") }
                                    Text(verbatim: sim)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("numberDetails.call.\(entry.id)")
                    }
                }
            }

            if let contact {
                Section {
                    NavigationLink(destination: ContactDetailView(contact: contact)) {
                        Label("Open Contact", systemImage: "person.crop.circle")
                    }
                }
            } else if model.contactsSource == .iphone {
                Section {
                    Button("Create New Contact") { creatingContact = true }
                }
            }

            Section {
                Button(role: isBlocked ? nil : .destructive) {
                    if isBlocked { model.setBlocked(number, false) }
                    else { confirmingBlock = true }
                } label: {
                    Text(isBlocked ? "Unblock this Caller" : "Block this Caller")
                }
                .disabled(!model.linkState.isConnected)
                .accessibilityIdentifier("numberDetails.block")
            }
        }
        .navigationTitle("Number Details")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(model.displayName(number), isPresented: $confirmingBlock, titleVisibility: .visible) {
            Button("Block Contact", role: .destructive) { model.setBlocked(number, true) }
        } message: {
            Text("You will not receive phone calls or messages from people on the block list.")
        }
        .sheet(isPresented: $creatingContact) {
            AppleContactEditor(identifier: nil, initialPhoneNumber: number)
        }
        .accessibilityIdentifier("numberDetails.list")
    }

    private var matchingPhone: Phone? {
        guard let contact else { return nil }
        let key = PhoneNumber.matchKey(number)
        return contact.phones.first { PhoneNumber.matchKey($0.n) == key }
    }

    private func phoneLabel(_ phone: Phone) -> some View {
        Group {
            if let custom = phone.label?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
                Text(verbatim: custom)
            } else {
                Text(LocalizedStringKey(phone.type.capitalized))
            }
        }
    }

    private func callType(_ type: Int) -> LocalizedStringKey {
        switch type {
        case 1: "Incoming Call"
        case 2: "Outgoing Call"
        case 3: "Missed Call"
        case 5: "Declined Call"
        case 6: "Blocked Call"
        default: "Call"
        }
    }
}
