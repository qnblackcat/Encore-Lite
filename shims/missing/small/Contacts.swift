// CNContact: Identifiable, which Contacts has on newer systems only. A generic type of the app that asks for it did not exist
// without it: Beeper ended when it read the contacts.
import Contacts
import Foundation

extension CNContact: @retroactive Identifiable {
    /// Contacts of the phone are named "<UUID>:ABPerson". Others get an identifier made from the name, the same one each time.
    public var id: UUID {
        if let own = UUID(uuidString: String(identifier.prefix(36))) { return own }
        var halves: (UInt64, UInt64) = (0xcbf2_9ce4_8422_2325, 0x8422_2325_cbf2_9ce4)
        for byte in identifier.utf8 {
            halves.0 = (halves.0 ^ UInt64(byte)) &* 0x100_0000_01b3
            halves.1 = (halves.1 &+ UInt64(byte)) &* 0x100_0000_01b3 ^ (halves.1 >> 29)
        }
        return withUnsafeBytes(of: halves) { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}
