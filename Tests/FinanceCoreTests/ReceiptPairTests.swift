import XCTest
@testable import FinanceCore

final class ReceiptPairTests: XCTestCase {
    func testDistinctEvidenceAndAmbiguity() {
        let body = "日期：2024-02-29\n金额：38.00\n方向：支出"
        let keys = "\n开票方编号: A-1\n凭证编号: "
        let a = body + keys + "XYZ"
        XCTAssertTrue(ReceiptPair.compare(a, body).contains("编号不全"))
        XCTAssertTrue(ReceiptPair.compare(a, "第 1 页\n" + a).contains("编号相同"))
        XCTAssertTrue(ReceiptPair.compare(a, body + keys + "ABC").contains("凭证编号不一致"))
        XCTAssertTrue(ReceiptPair.compare(a, a.replacingOccurrences(of:"38.00",with:"38.01")).contains("金额不一致"))
        for invalid in [a+"\n金额:?", a+"\n凭证编号: XYZ", a+"a", a+"\u{202e}", a+String(repeating:"X", count:62),
                        body+"\n第 2 页"+keys+"XYZ", body+keys+"１２"] {
            XCTAssertTrue(ReceiptPair.compare(a, invalid).contains("歧义"))
        }
    }
}
