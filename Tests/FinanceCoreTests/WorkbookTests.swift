import XCTest
@testable import FinanceCore

final class WorkbookTests: XCTestCase {
    func testRestrictedXLSX() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "workbook-v1", withExtension: "json"))
        let vectors = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url))
        XCTAssertEqual(vectors.count, 6)
        let input = try XCTUnwrap(vectors["valid"])
        let rows = try WalletWorkbook.read(input)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows[3][2], "合成商户")
        XCTAssertEqual(rows[3][3], "")
        XCTAssertEqual(rows[3][5], "38.00")
        for (name, bytes) in vectors where name != "valid" {
            XCTAssertThrowsError(try WalletWorkbook.read(bytes), name)
        }
        var damaged = input
        damaged[80] ^= 1
        XCTAssertThrowsError(try WalletWorkbook.read(damaged))
        XCTAssertThrowsError(try WalletWorkbook.read(input.dropLast()))
        XCTAssertThrowsError(try WalletWorkbook.read(Data(count: (16 << 20) + 1)))
    }
}
