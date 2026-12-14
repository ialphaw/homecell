import Contacts
import Foundation
import TetherCore

/// The Android phone's contacts copied into this iPhone's Contacts (Link › Numbers in other apps, off by default), so
/// the Phone app's Recents, Siri and caller ID show names as they would with the SIM in the iPhone (owner, 2026-12-01).
///
/// It only ever touches contacts it created itself: their identifiers are kept in `contacts-mirror.json`, they are put
/// in a "Tether" group, and a number already on one of the owner's own iPhone contacts is never copied again.
/// Switching it off deletes exactly those contacts and the group.
@MainActor
final class ContactsMirror {
    static let enabledKey = "contactsToIPhone"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// What the mirror knows of one copied contact: its iPhone identifier and the fingerprint it was written with.
    struct Entry: Codable, Equatable { var cn: String; var print: String }
    struct State: Codable, Equatable { var group: String?; var entries: [String: Entry] = [:] }

    /// What to change on the iPhone (pure, for tests).
    struct Plan: Equatable {
        var add: [Contact] = []
        var update: [Contact] = []
        var remove: [String] = []   // Android contact ids
        var isEmpty: Bool { add.isEmpty && update.isEmpty && remove.isEmpty }
    }

    /// Last nine digits of a number: "+98 912 345 6789", "09123456789" and "9123456789" are one number.
    nonisolated static func key(_ number: String) -> String { String(number.filter(\.isNumber).suffix(9)) }

    /// Name, numbers and e-mails: a contact is written again only when one of them changed.
    nonisolated static func fingerprint(_ c: Contact) -> String {
        ([c.name] + c.phones.map { "\($0.type):\($0.label ?? ""):\($0.n)" }.sorted() + c.emails.sorted()).joined(separator: "|")
    }

    /// The changes that make the iPhone's copies match [contacts]: a contact with no number is not copied, nor one whose
    /// numbers all belong to the owner's own iPhone contacts ([ownNumbers], keys); a copy whose contact is gone, lost its
    /// numbers or now duplicates an own contact is removed.
    nonisolated static func plan(_ contacts: [Contact], entries: [String: Entry], ownNumbers: Set<String>) -> Plan {
        var p = Plan()
        var wanted = Set<String>()
        for c in contacts {
            let keys = Set(c.phones.map { key($0.n) }.filter { !$0.isEmpty })
            guard !keys.isEmpty, !keys.isSubset(of: ownNumbers) else { continue }
            let id = String(c.id)
            wanted.insert(id)
            if let e = entries[id] {
                if e.print != fingerprint(c) { p.update.append(c) }
            } else {
                p.add.append(c)
            }
        }
        p.remove = entries.keys.filter { !wanted.contains($0) }.sorted()
        return p
    }

    private let store = CNContactStore()
    private let queue = DispatchQueue(label: "app.tether.contacts-mirror")
    private var lastHash: Int?
    /// One line for Link: how many are copied, or why not.
    private(set) var status: String?
    var onStatus: (() -> Void)?

    private static var file: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("contacts-mirror.json")
    }
    private static func load() -> State { (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State() }
    private static func save(_ s: State) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(s).write(to: file, options: .atomic)
    }

    /// After every change to the synced contacts (cheap when nothing changed): copies them when the switch is on.
    func contactsChanged(_ contacts: [Contact]) {
        guard Self.enabled else { return }
        let h = contacts.hashValue
        guard h != lastHash else { return }
        lastHash = h
        run(contacts)
    }

    /// The switch was turned on: ask for access, then copy everything.
    func turnOn(_ contacts: [Contact], done: @escaping (Bool) -> Void) {
        store.requestAccess(for: .contacts) { granted, _ in
            Task { @MainActor in
                if granted { self.lastHash = nil; self.run(contacts) } else { self.setStatus(String(localized: "Contacts access was refused: allow it in Settings › Homecell › Contacts.")) }
                done(granted)
            }
        }
    }

    /// The switch was turned off: the copies Tether made, and its group, are deleted.
    func turnOff() {
        lastHash = nil
        queue.async {
            var state = Self.load()
            let req = CNSaveRequest()
            let ids = state.entries.values.map(\.cn)
            let found = (try? self.store.unifiedContacts(matching: CNContact.predicateForContacts(withIdentifiers: ids), keysToFetch: [])) ?? []
            for c in found { if let m = c.mutableCopy() as? CNMutableContact { req.delete(m) } }
            if let g = state.group, let group = try? self.store.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [g])).first,
               let mg = group.mutableCopy() as? CNMutableGroup { req.delete(mg) }
            do { try self.store.execute(req); state = State(); Self.save(state) } catch {}
            Task { @MainActor in self.setStatus(nil) }
        }
    }

    private func setStatus(_ s: String?) { status = s; onStatus?() }

    private func run(_ contacts: [Contact]) {
        queue.async {
            let status = CNContactStore.authorizationStatus(for: .contacts)
            guard status == .authorized || Self.isLimited(status) else { return }
            var state = Self.load()
            do {
                let own = try self.ownNumbers(excluding: Set(state.entries.values.map(\.cn)))
                let plan = Self.plan(contacts, entries: state.entries, ownNumbers: own)
                if !plan.isEmpty { state = try self.apply(plan, state: state) }
                Self.save(state)
                let n = state.entries.count
                Task { @MainActor in self.setStatus(String(localized: "\(n) contacts from the Android phone in the Tether group")) }
            } catch {
                Task { @MainActor in self.setStatus(String(localized: "Could not copy contacts: \(error.localizedDescription)")) }
            }
        }
    }

    nonisolated private static func isLimited(_ s: CNAuthorizationStatus) -> Bool {
        if #available(iOS 18, *) { return s == .limited }
        return false
    }

    /// Number keys of the owner's own iPhone contacts (everything but the copies).
    nonisolated private func ownNumbers(excluding copies: Set<String>) throws -> Set<String> {
        var out = Set<String>()
        let req = CNContactFetchRequest(keysToFetch: [CNContactPhoneNumbersKey as CNKeyDescriptor])
        try store.enumerateContacts(with: req) { c, _ in
            guard !copies.contains(c.identifier) else { return }
            for p in c.phoneNumbers { let k = Self.key(p.value.stringValue); if !k.isEmpty { out.insert(k) } }
        }
        return out
    }

    nonisolated private func apply(_ plan: Plan, state: State) throws -> State {
        var state = state
        let group = try ensureGroup(&state)
        let req = CNSaveRequest()
        var added: [(String, CNMutableContact, String)] = []
        for c in plan.add {
            let m = CNMutableContact()
            Self.fill(m, from: c)
            req.add(m, toContainerWithIdentifier: nil)
            req.addMember(m, to: group)
            added.append((String(c.id), m, Self.fingerprint(c)))
        }
        let keys: [CNKeyDescriptor] = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey].map { $0 as CNKeyDescriptor }
        for c in plan.update {
            guard let e = state.entries[String(c.id)],
                  let found = try? store.unifiedContact(withIdentifier: e.cn, keysToFetch: keys),
                  let m = found.mutableCopy() as? CNMutableContact else { continue }
            Self.fill(m, from: c)
            req.update(m)
            state.entries[String(c.id)] = Entry(cn: e.cn, print: Self.fingerprint(c))
        }
        for id in plan.remove {
            if let e = state.entries[id], let found = try? store.unifiedContact(withIdentifier: e.cn, keysToFetch: []),
               let m = found.mutableCopy() as? CNMutableContact { req.delete(m) }
            state.entries[id] = nil
        }
        try store.execute(req)
        for (id, m, print) in added { state.entries[id] = Entry(cn: m.identifier, print: print) }
        return state
    }

    nonisolated private func ensureGroup(_ state: inout State) throws -> CNGroup {
        if let g = state.group, let found = try? store.groups(matching: CNGroup.predicateForGroups(withIdentifiers: [g])).first { return found }
        let g = CNMutableGroup()
        g.name = "Tether"
        let req = CNSaveRequest()
        req.add(g, toContainerWithIdentifier: nil)
        try store.execute(req)
        state.group = g.identifier
        return g
    }

    nonisolated private static func fill(_ m: CNMutableContact, from c: Contact) {
        m.givenName = c.name
        m.familyName = ""
        m.phoneNumbers = c.phones.map { p in
            let label: String = switch p.type {
            case "home": CNLabelHome
            case "work": CNLabelWork
            case "main": CNLabelPhoneNumberMain
            case "custom": p.label ?? CNLabelOther
            default: CNLabelPhoneNumberMobile
            }
            return CNLabeledValue(label: label, value: CNPhoneNumber(stringValue: p.n))
        }
        m.emailAddresses = c.emails.map { CNLabeledValue(label: CNLabelOther, value: $0 as NSString) }
    }
}
