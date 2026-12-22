#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore
final class AnswerEvidenceTests:XCTestCase,@unchecked Sendable {
    func testSharedGoldenAndStrictWholeReplyValidation()throws {
        let url=try XCTUnwrap(Bundle.module.url(forResource:"answer-evidence-v1",withExtension:"json"))
        let root=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        let facts=try JSONDecoder().decode([AnswerEvidence.Fact].self,from:JSONSerialization.data(withJSONObject:root["facts"]!))
        func json(_ value:Any)throws->String {String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)}
        for item in root["valid"] as! [[String:Any]] {XCTAssertEqual(try AnswerEvidence.parse(json(item["response"]!),facts:facts).map(\.amount),item["amounts"] as? [String])}
        for item in root["invalid"] as! [Any] {XCTAssertThrowsError(try AnswerEvidence.parse(json(item),facts:facts))}
        for text in root["invalid_raw"] as! [String] {XCTAssertThrowsError(try AnswerEvidence.parse(text,facts:facts))}
        XCTAssertThrowsError(try AnswerEvidence.number("-9223372036854775808"))
        XCTAssertThrowsError(try AnswerEvidence.number("-0"))
        XCTAssertThrowsError(try AnswerEvidence.parse(String(repeating:" ",count:8193),facts:facts))
        XCTAssertEqual(try AnswerEvidence.parse(AnswerEvidence.localResponse(facts),facts:facts).map(\.amount),facts.map(\.amount_minor))
    }
    private final class Permission:@unchecked Sendable {
        let lock=NSLock();var read:UUID?=UUID();let send=UUID()
        func get()->(read:UUID?,send:UUID?){lock.withLock{(read,send)}}
        var raw = #"["CNFA0001",[["value",["f1"]]]]"#
        func reply()->String{lock.withLock{raw}}
        func changeReply(_ value:String){lock.withLock{raw=value}}
        func restore(){lock.withLock{read=UUID()}}
        func revoke(){lock.withLock{read=nil}}
    }
    private final class Clock:@unchecked Sendable {
        let lock=NSLock();var instant=ContinuousClock.now
        func get()->ContinuousClock.Instant {lock.withLock{instant}}
        func expire(){lock.withLock{instant=instant.advanced(by:.seconds(301))}}
    }
    func testReadOnlyBasisExpiresWithPermissionsScopeAndSource()async throws {
        let permission=Permission(),clock=Clock()
        let adapter=FinanceService.DetailAdapter(provider:"synthetic",isolated:true,permission:{permission.get()},explain:{_ in permission.reply()})
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let tx=Posting(id:financeID(),business_date:"2024-02-01",entries:try [Entry("food",3800),Entry("bank",-3800)],note:"private-no-basis-note")
        _ = try journal.apply(.init(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[.init(txID:tx.id,parent:nil,replacement:tx)]),sync:false)
        let session=try FinanceSession(scope:.init(owner:"42",device:financeID(),session:"test",epoch:"1",generation:1),foreground:true,unlocked:true,writable:true)
        let service=FinanceService(isolated:journal,file:FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),session:session,detail:adapter,now:{clock.get()})
        func reply()async throws->FinanceService.AnswerReceipt {
            let read=try await service.authorizeDetailReadFromNativeView()
            let send=try await service.authorizeDetailSendFromNativeView(read)
            let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:[tx.id])
            _ = try await service.confirmDetailInferenceFromNativeView(preview)
            let receipt=await service.currentAnswerReceipt()
            return try XCTUnwrap(receipt)
        }
        let first=try await reply();let basis=await service.answerBasis(first,index:0)
        XCTAssertTrue(basis?.contains("3800") == true);XCTAssertFalse(basis?.contains(tx.id) == true)
        let command=try Booking(account:"bank",counterparty:"food",amount:"1",date:"2024-02-02").command(in:await service.snapshot())
        let change=try await service.prepare(command);_ = try await service.confirmFromNativeView(change)
        let stale=await service.answerBasis(first,index:0);XCTAssertNil(stale)
        permission.changeReply("收入9999元")
        do {_ = try await reply();XCTFail("unbound provider amount displayed")}catch{}
        let none=await service.currentAnswerReceipt();XCTAssertNil(none)
        permission.changeReply(#"["CNFA0001",[["value",["f1"]]]]"#)
        let expired=try await reply();clock.expire()
        let past=await service.answerBasis(expired,index:0);XCTAssertNil(past)
        let second=try await reply();permission.revoke()
        let revoked=await service.answerBasis(second,index:0);XCTAssertNil(revoked)
        permission.restore();_ = try await reply()
        session.revoke();let invalid=await service.currentAnswerReceipt();XCTAssertNil(invalid)
    }
}
#endif
