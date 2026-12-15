import XCTest
import CryptoKit
@testable import FinanceCore

final class WalletTests: XCTestCase {
    private var sample: Journal {
        Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
    }

    private func preview(_ bytes: Data, _ journal: Journal, source: String = "wallet01") throws -> StatementCSV.WalletPreview {
        try StatementCSV.walletPreview(bytes, sourceAccount: source, channels: ["绑定卡": "bank"],
                                       expense: "food", journal: journal, sourceKey: SymmetricKey(data: Data(0..<32)))
    }

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "csv")))
    }

    func testWalletIdentityAndClassification() throws {
        var j = sample
        for (version, expected) in [("wechat-v1", "7cb668ea883736d3f9085de5ec255287d947b6021ac1c02915f37525efd04a47"),
                                    ("alipay-v1", "5c7f6236be2ef116d6c6b4d9553d1ec3f0ce099bdc4f73a0390a70295bcbac4b")] {
            let data = try fixture(version)
            let p = try preview(data, j)
            XCTAssertEqual(p.wallet.version, version)
            XCTAssertEqual(p.headerLine, 3)
            XCTAssertEqual(p.total, 13)
            XCTAssertEqual(p.added, [4, 5])
            XCTAssertEqual(p.excluded, [11])
            XCTAssertEqual(p.preview.duplicates, [6])
            XCTAssertEqual(p.preview.review, [7,8,9,10,12,13,16])
            XCTAssertEqual(p.preview.invalid, [14,15])
            XCTAssertEqual(p.preview.command.changes.first?.replacement?.strong_key, expected)
            _ = try j.apply(p.preview.command, sync: false)
            let retry = try preview(Data([0xef,0xbb,0xbf]) + data, j)
            XCTAssertTrue(retry.added.isEmpty)
            XCTAssertEqual(retry.preview.duplicates, [4,5,6])
            XCTAssertNotEqual(retry.preview.fileHash, p.preview.fileHash)
            XCTAssertEqual(try preview(data, j, source: "other").added, [4,5])
        }
        XCTAssertEqual(try j.summary().expense, 15200)
    }

    func testWalletUnsafeOrAmbiguousInput() throws {
        let bytes = try fixture("wechat-v1")
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertThrowsError(try preview(bytes + bytes, sample))
        XCTAssertThrowsError(try preview(Data([0xff]) + bytes, sample))
        XCTAssertThrowsError(try preview(Data("=1\n".utf8) + bytes, sample))
        XCTAssertThrowsError(try preview(bytes, sample, source: "a:b"))
        for (before, after) in [("交易单号", "未知"), ("交易时间", "第1列")] {
            XCTAssertThrowsError(try preview(Data(text.replacingOccurrences(of: before, with: after).utf8), sample))
        }
        for (before, after) in [("12:00:00", "24:00:00"), ("合成商户", " @formula"), ("2024-02-29", "2023-02-29")] {
            let p = try preview(Data(text.replacingOccurrences(of: before, with: after).utf8), sample)
            XCTAssertTrue(p.preview.invalid.contains(4))
        }
        var journal = sample
        journal.openingDates["bank"] = "2024-03-01"
        XCTAssertTrue(try preview(bytes, journal).added.isEmpty)
        journal.openingDates = [:]
        journal.archived.insert("bank")
        XCTAssertTrue(try preview(bytes, journal).added.isEmpty)
    }
}
