#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class DetailInferenceTests:XCTestCase,@unchecked Sendable {
    private final class Permission:@unchecked Sendable {
        let lock=NSLock()
        var read:UUID?=UUID(),send:UUID?=UUID()
        func get()->(read:UUID?,send:UUID?) {lock.withLock{(read,send)}}
        func revoke(_ kind:String){lock.withLock{if kind=="read"{read=nil}else{send=nil}}}
    }
    private final class Clock:@unchecked Sendable {
        let lock=NSLock();var now=ContinuousClock.now
        func get()->ContinuousClock.Instant {lock.withLock{now}}
        func expire(){lock.withLock{now=now.advanced(by:.seconds(301))}}
    }
    private actor Recorder {
        var calls=[[FinanceService.DetailRow]]()
        func answer(_ rows:[FinanceService.DetailRow])->String {calls.append(rows);return "synthetic private explanation"}
    }
    private enum PrivateFault:Error {case failed(String)}
    private actor Gate {
        var started=false
        var notify:CheckedContinuation<Void,Never>?
        var response:CheckedContinuation<String,Error>?
        func answer(_ rows:[FinanceService.DetailRow]) async throws -> String {
            started=true;notify?.resume();notify=nil
            return try await withCheckedThrowingContinuation {response=$0}
        }
        func wait() async {if !started{await withCheckedContinuation{notify=$0}}}
        func finish(fault:Bool=false){
            if fault {response?.resume(throwing:PrivateFault.failed("detail-secret-late-fault"))}
            else {response?.resume(returning:"late private explanation")}
            response=nil
        }
    }
    private func make(_ adapter:FinanceService.DetailAdapter?,clock:Clock=Clock()) throws -> (FinanceService,[String]) {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        var ids=[String]()
        for value in 1...23 {
            let item=Posting(id:financeID(),business_date:"2024-02-29",entries:try [Entry("food",Int64(value)),Entry("bank",Int64(-value))],note:"detail-secret-note")
            ids.append(item.id)
            _ = try journal.apply(.init(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                changes:[.init(txID:item.id,parent:nil,replacement:item)]),sync:false)
        }
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        let service=FinanceService(isolated:journal,file:file,session:session,detail:adapter,now:{clock.get()})
        return (service,ids)
    }
    func testSummaryOrReadAloneNeverAuthorizesDetailTransmission() async throws {
        let (disabled,_)=try make(nil)
        let book=try await disabled.snapshot()
        _ = try await disabled.authorizeSummaryFromNativeView(scope:disabled.session.scope,book:book.bookID)
        do {_ = try await disabled.authorizeDetailReadFromNativeView();XCTFail("summary opened detail")}catch{}
        let permission=Permission();permission.revoke("send")
        let recorder=Recorder()
        let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{await recorder.answer($0)})
        let (service,_)=try make(adapter)
        let read=try await service.authorizeDetailReadFromNativeView()
        let candidates=try await service.detailCandidates(read,from:"2024-02-01",until:"2024-02-29")
        XCTAssertEqual(candidates.count,23)
        do {_ = try await service.authorizeDetailSendFromNativeView(read);XCTFail("read opened send")}catch{}
        let calls=await recorder.calls
        XCTAssertTrue(calls.isEmpty)
    }
    func testOnlySelectedFourFieldsReachDedicatedProviderOnce() async throws {
        let permission=Permission(),recorder=Recorder()
        let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{await recorder.answer($0)})
        let (service,ids)=try make(adapter)
        let read=try await service.authorizeDetailReadFromNativeView()
        let send=try await service.authorizeDetailSendFromNativeView(read)
        do {_ = try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:Array(ids.prefix(21)));XCTFail("too many rows")}catch{}
        do {_ = try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:[ids[0],ids[0]]);XCTFail("duplicate selection")}catch{}
        let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:Array(ids.prefix(2)))
        XCTAssertEqual(preview.rows.count,2)
        XCTAssertEqual(preview.provider,"synthetic provider")
        let result=try await service.confirmDetailInferenceFromNativeView(preview)
        XCTAssertEqual(result,"synthetic private explanation")
        do {_ = try await service.confirmDetailInferenceFromNativeView(preview);XCTFail("replayed send")}catch{}
        let calls=await recorder.calls
        XCTAssertEqual(calls.count,1)
        let encoded=try JSONEncoder().encode(calls[0])
        let rows=try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [[String:String]])
        XCTAssertTrue(rows.allSatisfy{Set($0.keys)==["date","currency","type","amount"]})
        XCTAssertFalse(String(decoding:encoded,as:UTF8.self).contains("detail-secret-note"))
        XCTAssertTrue(ids.allSatisfy{!String(decoding:encoded,as:UTF8.self).contains($0)})
    }
    func testChangedVersionRejectsPreviewBeforeAnyProviderRequest() async throws {
        let permission=Permission(),recorder=Recorder()
        let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{await recorder.answer($0)})
        let (service,ids)=try make(adapter)
        let read=try await service.authorizeDetailReadFromNativeView(),send=try await service.authorizeDetailSendFromNativeView(read)
        let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:[ids[0]])
        let book=try await service.snapshot()
        let row=Posting(id:financeID(),business_date:"2024-02-29",entries:try [Entry("food",1),Entry("bank",-1)])
        let ticket=try await service.prepare(.init(requestID:financeID(),bookID:book.bookID,currency:.CNY,changes:[.init(txID:row.id,parent:nil,replacement:row)]))
        _ = try await service.confirmFromNativeView(ticket)
        do {_ = try await service.confirmDetailInferenceFromNativeView(preview);XCTFail("stale preview sent")}catch{}
        let calls=await recorder.calls
        XCTAssertTrue(calls.isEmpty)
    }
    func testReadSendRevocationCancellationLockAndExpiryDiscardLateReplies() async throws {
        for kind in ["read","send","cancel","lock","expire","cancel-fault","lock-fault","task-cancel","task-cancel-fault"] {
            let permission=Permission(),gate=Gate(),clock=Clock()
            let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{try await gate.answer($0)})
            let (service,ids)=try make(adapter,clock:clock)
            let read=try await service.authorizeDetailReadFromNativeView(),send=try await service.authorizeDetailSendFromNativeView(read)
            let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-02-29",selected:[ids[0]])
            let work=Task {try await service.confirmDetailInferenceFromNativeView(preview)}
            await gate.wait()
            switch kind {
            case "read","send":permission.revoke(kind)
            case "cancel","cancel-fault":await service.cancelDetailInference(preview)
            case "lock","lock-fault":service.session.revoke();await service.lock()
            case "task-cancel","task-cancel-fault":work.cancel()
            default:clock.expire()
            }
            await gate.finish(fault:kind.hasSuffix("-fault"))
            do {_ = try await work.value;XCTFail("late reply after "+kind)}catch {
                XCTAssertFalse(String(describing:error).contains("detail-secret-late-fault"))
            }
        }
    }
}
#endif