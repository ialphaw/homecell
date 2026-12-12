import XCTest
@testable import TetherCore

final class PhoneContactsTests: XCTestCase {
    func testContactIDIsStablePositiveAndDistinct() {
        let a = PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAC:ABPerson")
        XCTAssertEqual(a, PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAC:ABPerson"))
        XCTAssertGreaterThan(a, 0)
        XCTAssertNotEqual(a, PhoneContactID.make("410FE041-5C4E-48DA-B4DE-04C15EA3DBAD:ABPerson"))
        XCTAssertGreaterThan(PhoneContactID.make(""), 0)
        // FNV-1a 64 of "a" is 0xaf63dc4c8601ec8c; top bit cleared.
        XCTAssertEqual(PhoneContactID.make("a"), Int64(bitPattern: 0xaf63dc4c8601ec8c & 0x7fff_ffff_ffff_ffff))
    }

    func testIndexMapsEveryNumberAndLaterContactWins() {
        let ali = Contact(id: 1, name: "Ali", phones: [Phone(n: "+98 912 111 2233", type: "mobile")], photo: "QUxJ")
        let sara = Contact(id: 2, name: "Sara", phones: [Phone(n: "09121112233", type: "mobile"), Phone(n: "+44 20 7946 0000", type: "work")])
        let idx = ContactIndex.build([ali, sara])
        XCTAssertEqual(idx.names[PhoneNumber.matchKey("+989121112233")], "Sara")
        XCTAssertEqual(idx.names[PhoneNumber.matchKey("+442079460000")], "Sara")
        XCTAssertEqual(idx.photos[PhoneNumber.matchKey("+989121112233")], "QUxJ")   // Sara has no photo: Ali's stays
        XCTAssertTrue(ContactIndex.build([Contact(id: 3, name: "X", phones: [Phone(n: "", type: "mobile")])]).names.isEmpty)
    }
}
