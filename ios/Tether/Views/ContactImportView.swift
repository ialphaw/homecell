import Contacts
import ContactsUI
import SwiftUI
import TetherCore

/// Contacts › Import from iPhone: iOS asks what the app may read (all contacts, or on iOS 18 the ones picked one by
/// one), the ones the Android phone does not have yet are listed, and the chosen ones are added there.
struct ContactImportView: View {
    @Environment(\.appModel) private var model
    @Environment(\.dismiss) private var dismiss
    private enum Phase {
        case loading, denied, ready
        case failed(String)
    }
    @State private var phase: Phase = .loading
    @State private var candidates: [ImportContact] = []
    @State private var duplicates = 0
    @State private var chosen: Set<String> = []
    @State private var limited = false
    @State private var pickingMore = false

    var body: some View { bodyContent }

    @ViewBuilder private var bodyContent: some View {
        let run = model.contactImport
        NavigationStack {
            Group {
                if let run { progress(run) } else { selection }
            }
            .navigationTitle("Import Contacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let run {
                        if !run.finished { Button("Stop") { model.stopContactImport() } }
                    } else {
                        Button("Cancel") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let run {
                        if run.finished { Button("Done") { dismiss() } }
                    } else {
                        Button("Import (\(chosen.count))") { model.importContacts(candidates.filter { chosen.contains($0.id) }) }
                            .disabled(chosen.isEmpty || !model.linkState.isConnected)
                    }
                }
            }
        }
        .interactiveDismissDisabled(run.map { !$0.finished } ?? false)
        .modifier(MoreContactsPicker(isPresented: $pickingMore) { Task { await load() } })
        .task { await load() }
        .onDisappear { model.dismissContactImport() }
    }

    @ViewBuilder private var selection: some View {
        switch phase {
        case .loading:
            ProgressView("Reading contacts…")
        case .denied:
            VStack(spacing: 12) {
                EmptyStateView("No Access to Contacts", systemImage: "person.crop.circle.badge.xmark",
                               description: Text("Allow access in Settings to import contacts."))
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .padding(.bottom)
            }
        case .failed(let message):
            Text(verbatim: message).foregroundStyle(.secondary).padding()
        case .ready:
            list
        }
    }

    private var list: some View {
        List {
            if limited {
                Section {
                    Button("Choose More Contacts…") { pickingMore = true }
                }
            }
            if !candidates.isEmpty {
                Section {
                    Button(chosen.count == candidates.count ? LocalizedStringKey("Deselect All") : LocalizedStringKey("Select All")) {
                        chosen = chosen.count == candidates.count ? [] : Set(candidates.map(\.id))
                    }
                    ForEach(candidates) { c in row(c) }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if duplicates > 0 { Text("Duplicates skipped: \(duplicates)") }
                        Text("Names, phone numbers and e-mail addresses are saved on the Android phone.")
                    }
                }
            } else {
                Section {
                    Text("No new contacts to import.").foregroundStyle(.secondary)
                } footer: {
                    if duplicates > 0 { Text("Duplicates skipped: \(duplicates)") }
                }
            }
        }
    }

    private func row(_ c: ImportContact) -> some View {
        let picked = chosen.contains(c.id)
        return Button { chosen.formSymmetricDifference([c.id]) } label: {
            HStack(spacing: 12) {
                Image(systemName: picked ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(picked ? Color("AccentColor") : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: c.name).foregroundStyle(Color.primary)
                    if let number = c.phones.first?.n {
                        Text(model.formatted(number)).font(.caption).foregroundStyle(Color.secondary)
                    } else if let email = c.emails.first {
                        Text(verbatim: email).font(.caption).foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private func progress(_ run: ContactImportRun) -> some View {
        VStack(spacing: 14) {
            if run.finished {
                let complete = run.unsaved == 0
                Image(systemName: complete ? "checkmark.circle" : "exclamationmark.circle").font(.system(size: 48))
                    .foregroundStyle(complete ? Color.green : Color.orange)
                Text("Imported: \(run.imported)").font(.headline)
                if !complete { Text("Not saved: \(run.unsaved)").foregroundStyle(.secondary) }
            } else {
                ProgressView(value: Double(run.done), total: Double(max(run.total, 1))).padding(.horizontal, 40)
                Text("Importing \(min(run.done + 1, run.total)) of \(run.total)…").foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private func load() async {
        #if DEBUG
        if AppModel.demoMode { show(Self.demoContacts); return }   // screenshots: the Simulator's own contacts are not read
        #endif
        if CNContactStore.authorizationStatus(for: .contacts) == .notDetermined {
            // On iOS 18 this is where the system offers all contacts or only chosen ones.
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        }
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .denied || status == .restricted || status == .notDetermined {
            phase = .denied
            return
        }
        if #available(iOS 18, *) { limited = status == .limited }
        do {
            show(try await Task.detached(priority: .userInitiated) { try ContactImport.readFromThisPhone() }.value)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func show(_ readable: [ImportContact]) {
        let usable = readable.filter { !$0.phones.isEmpty || !$0.emails.isEmpty }
        candidates = ContactImport.new(usable, existing: model.androidContacts)
        duplicates = usable.count - candidates.count
        chosen = Set(candidates.map(\.id))
        phase = .ready
    }

    #if DEBUG
    private static let demoContacts = [
        ImportContact(id: "1", name: "Leila Karimi", phones: [Phone(n: "+10000000004")], emails: []),
        ImportContact(id: "2", name: "Omid", phones: [Phone(n: "+10000000005", type: "work")], emails: []),
        ImportContact(id: "3", name: "Sara Ahmadi", phones: [Phone(n: "+15550101")], emails: []),
        ImportContact(id: "4", name: "Maya Lin", phones: [], emails: ["maya@example.com"]),
    ]
    #endif
}

/// iOS 18's picker for adding contacts to a limited access (nothing to add on older versions).
private struct MoreContactsPicker: ViewModifier {
    @Binding var isPresented: Bool
    let added: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.contactAccessPicker(isPresented: $isPresented) { _ in added() }
        } else {
            content
        }
    }
}
