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

    func testStatusDisagreementsDoNotConfirmEitherVersion() throws {
        let header="交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n"
        func row(_ status:String,_ id:String="x")->String {
            "2026-01-01 12:00:00,购买,a,b,支出,100,绑定卡,\(status),\(id),m,z\n"
        }
        let paid=row("支付成功")
        var book=sample
        let initial=try preview(Data((header+paid).utf8),book)
        _=try book.apply(initial.preview.command,sync:false)
        for status in ["处理中","交易关闭","支付失败"] {
            for both in [paid+row(status),row(status)+paid] {
                let result=try preview(Data((header+both+paid+row("支付成功","other")).utf8),sample)
                XCTAssertEqual(result.statusReview,[2,3,4])
                XCTAssertEqual(result.added,[5])
                XCTAssertEqual(result.total,4)
            }
            let changed=try preview(Data((header+row(status)).utf8),book)
            XCTAssertEqual(changed.statusReview,[2])
            XCTAssertTrue(changed.preview.command.changes.isEmpty)
        }
    }

    func testRefundInboxIsSeparateFromExpenses() throws {
        let csv = "交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n" +
            "2026-01-03 12:00:00,退款,a,b,收入,30,绑定卡,退款成功,x,m,z\n" +
            "2026-01-02 12:00:00,退款,a,b,收入,30,绑定卡,处理中,y,m,z\n" +
            "2026-01-01 12:00:00,购买,a,b,支出,100,绑定卡,支付成功,x,m,z\n"
        let rows = try preview(Data(csv.utf8), sample)
        XCTAssertEqual(rows.firstDay, "2026-01-01")
        XCTAssertEqual(rows.lastDay, "2026-01-03")
        XCTAssertEqual(rows.refunds.map(\.amount), [3000])
        XCTAssertEqual(rows.preview.review, [2,3])
        XCTAssertEqual(rows.added, [4])
        XCTAssertEqual(rows.totals, "新增 CNY 借 100 · 贷 100 · 差额 0")
        XCTAssertNotEqual(rows.refunds.first?.key, rows.preview.command.changes.first?.replacement?.strong_key)
        let repeated = csv + "2026-01-04 12:00:00,退款,a,b,收入,31,绑定卡,退款成功,x,m,z\n"
        XCTAssertTrue(try preview(Data(repeated.utf8), sample).refunds.isEmpty)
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
