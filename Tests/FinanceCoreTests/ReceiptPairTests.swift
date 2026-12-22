import XCTest
@testable import FinanceCore

final class ReceiptPairTests: XCTestCase {
    func testSingleTextRowMatchesCSVAndRejectsHiddenOrAmbiguousCells() throws {
        let url=try XCTUnwrap(Bundle.module.url(forResource:"receipt-pair-v1",withExtension:"json"))
        let fixtures=try JSONDecoder().decode([String:Data].self,from:Data(contentsOf:url))
        let csv=Data("日期,金额,方向,开票方编号,凭证编号\r\n2024-02-29,38.00,支出,A-1,XYZ\r\n".utf8)
        let text=try ReceiptPair.table(csv)
        let sheet=try ReceiptPair.table(XCTUnwrap(fixtures["valid"]))
        XCTAssertTrue(ReceiptPair.compare(text,sheet).contains("编号相同"))
        for (name,bytes) in fixtures where name != "valid" {
            XCTAssertThrowsError(try ReceiptPair.table(bytes),name)
        }
        XCTAssertThrowsError(try ReceiptPair.table(csv+csv))
    }

    func testStrongReceiptPairReusesOneExistingLinkWithoutMergingEqualPayments() throws {
        var j=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let a=financeID(),b=financeID(),id=financeID()
        for key in [id,financeID()] {
            let row=try Posting(id:key,business_date:"2024-02-29",entries:[Entry("food",3800),Entry("bank",-3800)])
            _=try j.apply(Mutation(requestID:financeID(),bookID:j.bookID,currency:.CNY,
                                    changes:[Revision(txID:key,parent:nil,replacement:row)]),sync:false)
        }
        let text="日期：2024-02-29\n金额：38.00\n方向：支出\n开票方编号：A-1\n凭证编号：XYZ"
        let csv=try ReceiptPair.table(Data("日期,金额,方向,开票方编号,凭证编号\r\n2024-02-29,38.00,支出,A-1,XYZ\r\n".utf8))
        func link(_ document:String) throws {
            let value=try j.originalChange(document,transaction:id,attaching:true)
            _=try j.apply(Mutation(requestID:financeID(),bookID:j.bookID,currency:.CNY,changes:[],originalLink:value),sync:false)
        }
        XCTAssertNil(ReceiptPair.reuse(a,text,b,csv,in:j))
        try link(a)
        XCTAssertEqual(ReceiptPair.reuse(a,text,b,csv,in:j)?.transaction,id)
        XCTAssertNil(ReceiptPair.reuse(a,text,b,csv+"2",in:j))
        try link(b)
        XCTAssertNil(ReceiptPair.reuse(a,text,b,csv,in:j))
        XCTAssertEqual(try j.summary().expense,7600)
        XCTAssertEqual(j.originalLinks.count,2)
    }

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
