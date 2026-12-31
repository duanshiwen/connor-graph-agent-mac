import XCTest
@testable import ConnorGraphAppSupport

final class LedgerDialogueTests: XCTestCase {
    func testRevisionAndRemoval() throws {
        let original = try LedgerSpending.parse("咖啡 16、地铁 4",previous: [])
        let edited = try LedgerSpending.parse("咖啡改为18",previous: original)
        XCTAssertEqual(edited.map(\.amount),["18","4"])
        XCTAssertEqual(try LedgerSpending.parse("地铁先别记",previous: edited),[edited[0]])
        XCTAssertThrowsError(try LedgerSpending.parse("咖啡改为18",previous: original+original))
    }
    func testNoImplicitPayment() {
        for input in ["买了两杯18","帮我算 500 元够不够买耳机","打算买个699的耳机","微信转500到银行卡"] {
            XCTAssertThrowsError(try LedgerSpending.parse(input,previous: []))
        }
    }
}
