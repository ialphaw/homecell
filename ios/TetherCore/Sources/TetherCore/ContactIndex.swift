/// Names and photos by `PhoneNumber.matchKey`, from a contact list: what Recents, Messages and calls show.
/// A later contact sharing a number replaces an earlier one's name; a photo is replaced only by another photo.
public struct ContactIndex: Sendable, Equatable {
    public var names: [String: String] = [:]
    public var photos: [String: String] = [:]

    public init() {}

    public static func build(_ contacts: [Contact]) -> ContactIndex {
        var idx = ContactIndex()
        for c in contacts {
            for ph in c.phones {
                let k = PhoneNumber.matchKey(ph.n)
                guard !k.isEmpty else { continue }
                idx.names[k] = c.name
                if let photo = c.photo { idx.photos[k] = photo }
            }
        }
        return idx
    }
}
