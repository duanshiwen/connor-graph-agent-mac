import XCTest
import CryptoKit
@testable import FinanceCore

final class WorkbookTests: XCTestCase {
    func testWalletPreviewRetainsWorkbookIdentity() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "workbook-v1", withExtension: "json"))
        let vectors = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url))
        let bytes = try XCTUnwrap(vectors["valid"])
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let key = SymmetricKey(data: Data(0..<32))
        func preview(_ data: Data) throws -> StatementCSV.WalletPreview {
            try StatementCSV.walletPreview(data, sourceAccount: "wallet01", channels: ["绑定卡": "bank"],
                                           expense: "food", journal: j, sourceKey: key)
        }
        let selection = try StatementCSV.inspectWallet(bytes)
        XCTAssertEqual(selection.channels, ["绑定卡"])
        let p = try preview(bytes)
        XCTAssertEqual(p.added, [4,5])
        XCTAssertEqual(p.preview.fileHash, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        _ = try j.apply(p.preview.command, sync: false)
        XCTAssertEqual(try j.summary().expense, 7600)
        XCTAssertEqual(try preview(bytes).preview.duplicates, [4,5])
        let csv = try XCTUnwrap(Bundle.module.url(forResource: "wechat-v1", withExtension: "csv"))
        XCTAssertTrue(try preview(Data(contentsOf: csv)).added.isEmpty)
        for (name, data) in vectors where name != "valid" {
            XCTAssertThrowsError(try preview(data), name)
        }
    }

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
