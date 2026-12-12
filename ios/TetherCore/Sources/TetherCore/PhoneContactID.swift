/// A stable, positive id for an iPhone contact (CNContact.identifier → FNV-1a 64, top bit cleared; never 0),
/// so iPhone contacts fit `Contact.id` alongside the Android phone's ids.
public enum PhoneContactID {
    public static func make(_ identifier: String) -> Int64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in identifier.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        let v = Int64(bitPattern: h & 0x7fff_ffff_ffff_ffff)
        return v == 0 ? 1 : v
    }
}
