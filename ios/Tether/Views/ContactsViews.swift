import Perception
import SwiftUI
import TetherCore

struct ContactsView: View {
    @Environment(\.appModel) private var model
    @State private var search = ""
    @State private var adding = false
    @State private var importing = false

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            List {
                // Favourites first, as in the Phone app.
                if search.isEmpty && !model.favourites.isEmpty {
                    Section("Favourites") {
                        ForEach(model.favourites) { c in FavouriteRow(contact: c) }
                    }
                }
                Section {
                    ForEach(filtered) { c in
                        NavigationLink {
                            ContactDetailView(contact: c)
                        } label: {
                            HStack(spacing: 12) {
                                Avatar(name: c.name, photo: c.photo, size: 36)
                                Text(c.name)
                                if c.starred { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow) }
                            }
                        }
                        .accessibilityIdentifier("contact.\(c.id)")
                    }
                } header: {
                    // No empty header: it left a blank band under the search bar.
                    if search.isEmpty && !model.favourites.isEmpty { Text("All Contacts") }
                }
            }
            .listStyle(.plain)
            .accessibilityIdentifier("contacts.list")
            .overlay {
                if model.contactsSource == .iphone && model.phoneContactsAccess == .denied {
                    VStack(spacing: 12) {
                        EmptyStateView("No Access to Contacts", systemImage: "person.crop.circle.badge.xmark",
                                       description: Text("Allow Cellular to use your contacts in Settings."))
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .padding(.bottom)
                    }
                } else if model.contacts.isEmpty &&
                            !(model.contactsSource == .iphone && model.phoneContactsAccess == .unknown) {
                    EmptyStateView("No contacts", systemImage: "person.crop.circle")
                }
            }
            .searchable(text: $search, prompt: Text("Search contacts"))
            .scrollDismissesKeyboard(.immediately)
            .refreshable {
                if model.contactsSource == .iphone { model.reloadPhoneContacts() }
                else { model.requestSync() }
            }
            .navigationTitle("Contacts")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { hideKeyboard(); adding = true } label: { Label("New contact", systemImage: "person.badge.plus") }
                        if model.contactsSource == .android {
                            Button { hideKeyboard(); importing = true } label: { Label("Import from iPhone", systemImage: "square.and.arrow.down") }
                        }
                    } label: { Image(systemName: "plus").accessibilityLabel(Text("Add")) }
                    .disabled(model.contactsSource == .android && !model.linkState.isConnected)
                    .accessibilityIdentifier("contacts.add")
                }
            }
            .sheet(isPresented: $adding) {
                if model.contactsSource == .iphone {
                    AppleContactEditor(identifier: nil)
                } else {
                    AddContactView().environment(\.appModel, AppModel.shared).environment(\.router, Router.shared)
                }
            }
            .sheet(isPresented: $importing) { ContactImportView().environment(\.appModel, AppModel.shared).environment(\.router, Router.shared) }
            .onAppear {
                if model.contactsSource == .iphone && model.phoneContactsAccess == .unknown {
                    model.requestPhoneContactsAccess()
                }
            }
            #if DEBUG
            .onAppear { if ProcessInfo.processInfo.arguments.contains("-TetherDemoImport") { importing = true } }   // screenshots
            #endif
            .linkStatus()
        }
    }

    private var filtered: [Contact] {
        guard !search.isEmpty else { return model.contacts }
        return model.contacts.filter { c in
            SearchText.matches(search, names: [c.name] + c.emails, numbers: c.phones.map(\.n))
        }
    }
}

/// A favourite: tap to call (its first number, on the SIM Link › SIM for calls picks), ⓘ for the contact.
struct FavouriteRow: View {
    @Environment(\.appModel) private var model
    @State private var showingDetail = false
    let contact: Contact

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Avatar(name: contact.name, photo: contact.photo, size: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(contact.name)
                    if let p = contact.phones.first {
                        Text(LocalizedStringKey(p.type.capitalized)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if let p = contact.phones.first { model.call(p.n, rememberedFor: p.n) }
            }
            Button { showingDetail = true } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).fixedSize()
                .accessibilityIdentifier("favourite.info.\(contact.id)")
        }
        .navigationDestination(isPresented: $showingDetail) { ContactDetailView(contact: contact) }
        .swipeActions {
            Button { model.setStarred(contact.id, false) } label: { Label("Remove", systemImage: "star.slash") }.tint(.orange)
        }
    }
}

private struct PhoneContactEditTarget: Identifiable {
    let id: String
}

private enum ContactDetailAction: String, Identifiable {
    case message
    case call

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .message: "Message"
        case .call: "Call"
        }
    }
}

struct ContactDetailView: View {
    @Environment(\.appModel) private var model
    @Environment(\.openURL) private var openURL
    /// The contact as it was when the row was tapped; the live copy follows edits and re-syncs.
    let original: Contact
    @State private var editing = false
    @State private var phoneContactToEdit: PhoneContactEditTarget?
    @State private var confirmBlock = false
    @State private var choosingNumberFor: ContactDetailAction?

    init(contact: Contact) { original = contact }
    private var contact: Contact { model.contacts.first { $0.id == original.id } ?? original }

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        List {
            Section {
                VStack(spacing: 16) {
                    Avatar(name: contact.name, photo: contact.photo, size: 96)
                    Text(contact.name).font(.title2.weight(.semibold))
                    HStack(spacing: 8) {
                        Button { start(.message) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: "message.fill").font(.system(size: 20))
                                Text("Message").font(.caption2).textCase(.lowercase)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 60)
                            .foregroundStyle(Color.accentColor)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Message"))
                        .disabled(contact.phones.isEmpty)

                        Button { start(.call) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: "phone.fill").font(.system(size: 20))
                                Text("Call").font(.caption2).textCase(.lowercase)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 60)
                            .foregroundStyle(Color.accentColor)
                            .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Call"))
                        .disabled(contact.phones.isEmpty)

                        if let email = contact.emails.first {
                            Button { openMail(to: email) } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: "envelope.fill").font(.system(size: 20))
                                    Text("Mail").font(.caption2).textCase(.lowercase)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 60)
                                .foregroundStyle(Color.accentColor)
                                .background(Color(.secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Mail"))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            }
            Section {
                ForEach(contact.phones, id: \.self) { p in
                    Button { model.call(p.n, rememberedFor: p.n) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                phoneLabel(p)
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(model.formatted(p.n)).environment(\.layoutDirection, .leftToRight)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { model.call(p.n, rememberedFor: p.n) } label: {
                            Label("Call", systemImage: "phone")
                        }
                        Button { openThread(p.n) } label: {
                            Label("Message", systemImage: "message")
                        }
                        Button { UIPasteboard.general.string = p.n } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    }
                }
                ForEach(contact.emails, id: \.self) { e in
                    VStack(alignment: .leading) {
                        Text("Email").font(.caption).foregroundStyle(.secondary)
                        Text(e)
                    }
                }
            }
            if !contact.phones.isEmpty {
                Section {
                    // Like Contacts: one row for the whole contact (all of its numbers).
                    let blocked = contact.phones.contains { model.isBlocked($0.n) }
                    Button(role: blocked ? nil : .destructive) {
                        if blocked { for p in contact.phones where model.isBlocked(p.n) { model.setBlocked(p.n, false) } }
                        else { confirmBlock = true }
                    } label: {
                        Text(blocked ? "Unblock this Caller" : "Block this Caller").foregroundStyle(blocked ? Color.accentColor : .red)
                    }
                    .disabled(!model.linkState.isConnected)
                    .accessibilityIdentifier("contact.block")
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .accessibilityIdentifier("contact.detail")
        .confirmationDialog(contact.name, isPresented: $confirmBlock, titleVisibility: .visible) {
            Button("Block Contact", role: .destructive) { for p in contact.phones { model.setBlocked(p.n, true) } }
        } message: {
            Text("You will not receive phone calls or messages from people on the block list.")
        }
        .sheet(item: $choosingNumberFor) { action in
            NavigationStack {
                List {
                    ForEach(contact.phones, id: \.self) { p in
                        Button {
                            choosingNumberFor = nil
                            perform(action, for: p)
                        } label: {
                            HStack(spacing: 8) {
                                phoneLabel(p).foregroundStyle(.secondary)
                                Text(model.formatted(p.n)).environment(\.layoutDirection, .leftToRight)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.insetGrouped)
                .navigationTitle(action.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { choosingNumberFor = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { model.setStarred(contact.id, !contact.starred) } label: {
                    Image(systemName: contact.starred ? "star.fill" : "star").foregroundStyle(contact.starred ? .yellow : .accentColor)
                }
                .accessibilityLabel(Text(contact.starred ? "Remove from Favourites" : "Add to Favourites"))
                .disabled(model.contactsSource == .android && !model.linkState.isConnected)
                .accessibilityIdentifier("contact.star")
                Button("Edit") {
                    if model.contactsSource == .iphone {
                        guard let identifier = model.phoneContactIdentifier(for: contact.id) else { return }
                        phoneContactToEdit = PhoneContactEditTarget(id: identifier)
                    } else {
                        editing = true
                    }
                }
                .disabled(model.contactsSource == .android && !model.linkState.isConnected)
                .accessibilityIdentifier("contact.edit")
            }
        }
        .sheet(item: $phoneContactToEdit) { target in
            AppleContactEditor(identifier: target.id)
        }
        .sheet(isPresented: $editing) {
            EditContactView(contact: contact).environment(\.appModel, AppModel.shared).environment(\.router, Router.shared)
        }
    }

    private func start(_ action: ContactDetailAction) {
        guard let phone = contact.phones.first else { return }
        guard contact.phones.count > 1 else {
            perform(action, for: phone)
            return
        }
        choosingNumberFor = action
    }

    private func perform(_ action: ContactDetailAction, for phone: Phone) {
        switch action {
        case .message: openThread(phone.n)
        case .call: model.call(phone.n, rememberedFor: phone.n)
        }
    }

    private func phoneLabel(_ phone: Phone) -> Text {
        if let label = phone.label, !label.trimmingCharacters(in: .whitespaces).isEmpty {
            Text(verbatim: label)
        } else {
            Text(LocalizedStringKey(phone.type.capitalized))
        }
    }

    private func openMail(to address: String) {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        if let url = components.url { openURL(url) }
    }

    private func openThread(_ number: String) {
        if let t = model.thread(for: number) {
            Router.shared.open(thread: t)
        } else {
            Router.shared.compose(to: number)   // no conversation yet: a new message to this number
        }
    }
}

struct AddContactView: View {
    @Environment(\.appModel) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var phone = ""
    @State private var type = "mobile"
    @State private var email = ""

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name) }
                Section {
                    TextField("Phone", text: $phone).keyboardType(.phonePad)
                    Picker("Type", selection: $type) {
                        Text("Mobile").tag("mobile"); Text("Home").tag("home"); Text("Work").tag("work"); Text("Other").tag("other")
                    }
                    TextField("Email", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                }
                Section { Text("The contact is saved on your Android phone.").font(.footnote).foregroundStyle(.secondary) }
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDoneButton()
            .navigationTitle("New contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.addContact(name: name, phones: phone.isEmpty ? [] : [Phone(n: phone, type: type)],
                                         emails: email.isEmpty ? [] : [email])
                        dismiss()
                    }
                    .disabled(name.isEmpty || (phone.isEmpty && email.isEmpty))
                }
            }
        }
    }
}

/// Edit an existing contact, laid out like the iOS Contacts editor: name, then phone and e-mail rows that
/// can be added, retyped and removed. Saving rewrites the contact on the Android phone.
struct EditContactView: View {
    @Environment(\.appModel) private var model
    @Environment(\.dismiss) private var dismiss
    let contact: Contact

    /// `label`: the number's custom kind from the Android phone ("Satellite"); kept unless another kind is picked.
    struct PhoneRow: Identifiable { let id = UUID(); var number: String; var type: String; var label: String? = nil }
    private struct EmailRow: Identifiable { let id = UUID(); var address: String }
    @State private var name = ""
    @State private var phones: [PhoneRow] = []
    @State private var emails: [EmailRow] = []
    private let types = ["mobile", "home", "work", "main", "other"]

    /// Picker tag for "keep the custom kind" (never sent: it goes out as type "other" with the label).
    static let custom = "custom"

    /// What the Android phone stores: a kept custom kind is sent with its label; picking a standard kind for a
    /// custom one sends an empty label (clears it); otherwise no label (protocol §5 contact.update).
    static func phone(from row: PhoneRow) -> Phone {
        let n = row.number.trimmingCharacters(in: .whitespaces)
        if row.type == custom, let label = row.label { return Phone(n: n, type: "other", label: label) }
        return Phone(n: n, type: row.type, label: row.label != nil ? "" : nil)
    }

    var body: some View { WithPerceptionTracking { bodyContent } }

    @ViewBuilder private var bodyContent: some View {
        NavigationStack {
            Form {
                Section {
                    HStack { Spacer(); Avatar(name: name.isEmpty ? contact.name : name, photo: contact.photo, size: 80); Spacer() }
                        .listRowBackground(Color.clear)
                    TextField("Name", text: $name)
                }
                Section {
                    ForEach($phones) { $p in
                        HStack {
                            Picker("", selection: $p.type) {
                                if let label = p.label { Text(verbatim: label).tag(Self.custom) }
                                ForEach(types, id: \.self) { Text(LocalizedStringKey($0.capitalized)).tag($0) }
                            }
                            .labelsHidden().fixedSize()
                            TextField("Phone", text: $p.number).keyboardType(.phonePad)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                    }
                    .onDelete { phones.remove(atOffsets: $0) }
                    Button { phones.append(PhoneRow(number: "", type: "mobile")) } label: {
                        Label("Add phone", systemImage: "plus.circle.fill")
                    }
                }
                Section {
                    ForEach($emails) { $e in
                        TextField("Email", text: $e.address).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    }
                    .onDelete { emails.remove(atOffsets: $0) }
                    Button { emails.append(EmailRow(address: "")) } label: {
                        Label("Add email", systemImage: "plus.circle.fill")
                    }
                }
                Section { Text("Changes are saved on your Android phone.").font(.footnote).foregroundStyle(.secondary) }
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDoneButton()
            .navigationTitle("Edit contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        let ps = phones.map { Self.phone(from: $0) }.filter { !$0.n.isEmpty }
                        let es = emails.map { $0.address.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        model.updateContact(id: contact.id, name: name.trimmingCharacters(in: .whitespaces), phones: ps, emails: es)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !model.linkState.isConnected)
                }
            }
            .onAppear {
                name = contact.name
                phones = contact.phones.map { p in
                    let label = p.label.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                    return PhoneRow(number: p.n, type: label != nil ? Self.custom : (types.contains(p.type) ? p.type : "other"), label: label)
                }
                emails = contact.emails.map { EmailRow(address: $0) }
            }
        }
    }
}
