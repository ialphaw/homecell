import XCTest
@testable import TetherCore

final class SearchTests: XCTestCase {
    func testNamesFoldPersianVariantsAndCase() {
        XCTAssertTrue(SearchText.matches("علی", names: ["علي رضايي"], numbers: []))      // Arabic yeh in the contact
        XCTAssertTrue(SearchText.matches("کریم", names: ["كريم"], numbers: []))           // Arabic kaf / yeh
        XCTAssertTrue(SearchText.matches("sara", names: ["Sára Ahmadi"], numbers: []))
        XCTAssertFalse(SearchText.matches("nima", names: ["Sara"], numbers: ["+15550101"]))
    }

    func testNumbersMatchAcrossNotations() {
        XCTAssertTrue(SearchText.matches("0912 123", names: [], numbers: ["+98 912 123 4567"]))
        XCTAssertTrue(SearchText.matches("۰۹۱۲۱۲۳", names: [], numbers: ["+989121234567"]))
        XCTAssertTrue(SearchText.matches("4567", names: [], numbers: ["09121234567"]))
        XCTAssertFalse(SearchText.matches("4568", names: [], numbers: ["09121234567"]))
        XCTAssertFalse(SearchText.matches("a", names: [], numbers: ["0912"]))
    }

    /// The bold part of a message hit must be the original text's own characters, also where folding drops one (a
    /// ZWNJ) or the text spells a letter another way than the query.
    func testHitRangeMapsBackToTheOriginalText() {
        let t = "Hey, are you BOOKED for 7:30?"
        XCTAssertEqual(SearchText.range(of: "booked", in: t).map { String(t[$0]) }, "BOOKED")
        let fa = "می\u{200C}خواهم كتاب بخرم"                       // ZWNJ, then an Arabic kaf
        XCTAssertEqual(SearchText.range(of: "کتاب", in: fa).map { String(fa[$0]) }, "كتاب")
        XCTAssertEqual(SearchText.range(of: "بخرم", in: fa).map { String(fa[$0]) }, "بخرم")
        XCTAssertNil(SearchText.range(of: "zz", in: t))
        XCTAssertNil(SearchText.range(of: "  ", in: t))
    }

    func testSnippetStartsNearADeepHitAndKeepsItsRange() {
        let t = "One two three four five six seven eight nine ten eleven twelve thirteen booked fourteen"
        let hit = SearchText.range(of: "booked", in: t)!
        let (s, r) = SearchText.snippet(t, around: hit)
        XCTAssertTrue(s.hasPrefix("…"))
        XCTAssertEqual(String(s[r]), "booked")
        XCTAssertLessThan(s.count, t.count)
        let short = "We booked the table"
        let (s2, r2) = SearchText.snippet(short, around: SearchText.range(of: "booked", in: short)!)
        XCTAssertEqual(s2, short)
        XCTAssertEqual(String(s2[r2]), "booked")
    }
}
