import Contacts
import Foundation
import Perception
import TetherCore

@MainActor @Perceptible
final class PhoneContacts {
    enum Access: Equatable {
        case unknown, granted, denied
    }

    static let favouritesKey = "iphoneFavourites"

    private(set) var list: [Contact] = []
    private(set) var identifiers: [Int64: String] = [:]
    private(set) var access: Access = .unknown

    @PerceptionIgnored private lazy var store = CNContactStore()
    @PerceptionIgnored private var changeObserver: NSObjectProtocol?
    @PerceptionIgnored private var loadGeneration = 0
    @PerceptionIgnored private var accessRequestPending = false
    @PerceptionIgnored var onReload: (() -> Void)?
    @PerceptionIgnored var onContactsChanged: (() -> Void)?

    init() {
        changeObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.onReload?() }
        }
    }

    func requestAccess() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        access = Self.access(for: status)
        switch access {
        case .granted:
            reload()
        case .denied:
            clearContacts()
        case .unknown:
            guard !accessRequestPending else { return }
            accessRequestPending = true
            store.requestAccess(for: .contacts) { [weak self] granted, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.accessRequestPending = false
                    self.access = granted ? .granted : .denied
                    if granted { self.reload() } else { self.clearContacts() }
                }
            }
        }
    }

    func reload() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        access = Self.access(for: status)
        guard access == .granted else {
            clearContacts()
            return
        }

        loadGeneration += 1
        let generation = loadGeneration
        let favourites = Set(UserDefaults.standard.stringArray(forKey: Self.favouritesKey) ?? [])
        let loading = Task.detached(priority: .userInitiated) { () throws -> (contacts: [Contact], identifiers: [Int64: String]) in
            let keys: [CNKeyDescriptor] = [
                CNContactIdentifierKey as CNKeyDescriptor,
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactEmailAddressesKey as CNKeyDescriptor,
                CNContactThumbnailImageDataKey as CNKeyDescriptor,
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            let store = CNContactStore()
            var contacts: [Contact] = []
            var identifiers: [Int64: String] = [:]

            try store.enumerateContacts(with: request) { contact, _ in
                let phones = contact.phoneNumbers.compactMap { labeled in
                    let phone = ContactImport.phone(labeled.value.stringValue, label: labeled.label)
                    return phone.n.isEmpty ? nil : phone
                }
                let emails = contact.emailAddresses.map { $0.value as String }.filter { !$0.isEmpty }
                guard !phones.isEmpty || !emails.isEmpty else { return }

                let formattedName = CNContactFormatter.string(from: contact, style: .fullName)
                let name = formattedName.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (contact.organizationName.isEmpty ? nil : contact.organizationName)
                    ?? phones.first?.n
                    ?? ""
                let id = PhoneContactID.make(contact.identifier)
                identifiers[id] = contact.identifier
                contacts.append(Contact(
                    id: id,
                    name: name,
                    phones: phones,
                    emails: emails,
                    photo: contact.thumbnailImageData?.base64EncodedString(),
                    starred: favourites.contains(contact.identifier)
                ))
            }
            contacts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return (contacts, identifiers)
        }

        Task { @MainActor [weak self] in
            do {
                let loaded = try await loading.value
                guard let self, self.loadGeneration == generation else { return }
                self.list = loaded.contacts
                self.identifiers = loaded.identifiers
                self.onContactsChanged?()
            } catch {
                NSLog("[contacts] iPhone contacts could not be loaded: %@", "\(error)")
            }
        }
    }

    func setStarred(_ id: Int64, _ on: Bool) {
        guard let identifier = identifiers[id] else { return }
        var favourites = Set(UserDefaults.standard.stringArray(forKey: Self.favouritesKey) ?? [])
        if on { favourites.insert(identifier) } else { favourites.remove(identifier) }
        UserDefaults.standard.set(favourites.sorted(), forKey: Self.favouritesKey)
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].starred = on
        onContactsChanged?()
    }

    private func clearContacts() {
        loadGeneration += 1
        list = []
        identifiers = [:]
        onContactsChanged?()
    }

    private static func access(for status: CNAuthorizationStatus) -> Access {
        if #available(iOS 18, *), status == .limited { return .granted }
        switch status {
        case .authorized: return .granted
        case .limited: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .unknown
        @unknown default: return .denied
        }
    }
}
