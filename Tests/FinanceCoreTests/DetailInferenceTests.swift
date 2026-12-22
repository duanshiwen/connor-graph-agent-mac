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
        func answer(_ rows:[FinanceService.DetailRow])->String {calls.append(rows);return #"["CNFA0001",[["value",["f1"]]]]"#}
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
        let candidates=try await service.detailCandidates(read,from:"2024-02-01",until:"2024-03-01")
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
        let exclusive=try await service.detailCandidates(read,from:"2024-02-01",until:"2024-02-29")
        XCTAssertTrue(exclusive.isEmpty,"exclusive cutoff must omit the February 29 rows")
        let send=try await service.authorizeDetailSendFromNativeView(read)
        do {_ = try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:Array(ids.prefix(21)));XCTFail("too many rows")}catch{}
        do {_ = try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:[ids[0],ids[0]]);XCTFail("duplicate selection")}catch{}
        let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:Array(ids.prefix(2)))
        XCTAssertEqual(preview.rows.count,2)
        XCTAssertEqual(preview.provider,"synthetic provider")
        let result=try await service.confirmDetailInferenceFromNativeView(preview)
        XCTAssertTrue(result.contains(preview.rows[0].amount))
        let currentReceipt=await service.currentAnswerReceipt()
        let receipt=try XCTUnwrap(currentReceipt)
        let basis=await service.answerBasis(receipt,index:0)
        XCTAssertTrue(basis?.contains("f1") == true)
        do {_ = try await service.confirmDetailInferenceFromNativeView(preview);XCTFail("replayed send")}catch{}
        let calls=await recorder.calls
        XCTAssertEqual(calls.count,1)
        let encoded=try JSONEncoder().encode(calls[0])
        let rows=try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [[String:Any]])
        XCTAssertTrue(rows.allSatisfy{Set($0.keys)==["date","currency","type","amount","answer_protocol","facts"]})
        XCTAssertFalse(String(decoding:encoded,as:UTF8.self).contains("detail-secret-note"))
        XCTAssertTrue(ids.allSatisfy{!String(decoding:encoded,as:UTF8.self).contains($0)})
    }
    func testChangedVersionRejectsPreviewBeforeAnyProviderRequest() async throws {
        let permission=Permission(),recorder=Recorder()
        let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{await recorder.answer($0)})
        let (service,ids)=try make(adapter)
        let read=try await service.authorizeDetailReadFromNativeView(),send=try await service.authorizeDetailSendFromNativeView(read)
        let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:[ids[0]])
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
            let preview=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:[ids[0]])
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
    func testEntityOnlyCurrentRowsAndFeedChangesAreBoundToDetailConsent() async throws {
        struct Sample:Decodable {let book:String;let operations:[EntityStream.Edit]}
        let url=try XCTUnwrap(Bundle.module.url(forResource:"entity-ledger-v1",withExtension:"json"))
        let sample=try JSONDecoder().decode(Sample.self,from:Data(contentsOf:url))
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"],bookID:sample.book)
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let permission=Permission(),recorder=Recorder(),content=SymmetricKey(size:.bits256)
        let adapter=FinanceService.DetailAdapter(provider:"synthetic provider",isolated:true,permission:{permission.get()},explain:{await recorder.answer($0)})
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer{try? FileManager.default.removeItem(at:folder)}
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:SymmetricKey(size:.bits256),detail:adapter)
        let access=ImportSendAccess(session:session,book:sample.book,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])
        let peer=financeID()
        func receive(_ edits:[EntityStream.Edit],after:Int) async throws {
            let rows=try edits.enumerated().map {offset,edit -> [String:Any] in
                let record=try FinanceRecord.seal(JSONEncoder().encode(edit),owner:"42",epoch:"1",version:"1",key:content)
                return ["cursor":String(after+offset+1),"deviceId":peer,"recordId":record.recordId,
                    "envelope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(record.envelope))]
            }
            let cursor=String(after+edits.count)
            try await service.receivePage(scope:scope,after:String(after),data:JSONSerialization.data(withJSONObject:["records":rows,"nextCursor":cursor,"highWater":cursor,"hasMore":false]))
        }
        try await receive(Array(sample.operations.prefix(2)),after:0)
        let local=try await service.snapshot()
        XCTAssertTrue(local.ledger.transactions.isEmpty)
        do{_ = try await service.authorizeDetailReadFromNativeView();XCTFail("silently ignored entity feed")}catch{}
        let read=try await service.authorizeDetailReadFromNativeView(access:access)
        let rows=try await service.detailCandidates(read,from:"2024-02-01",until:"2024-03-01")
        XCTAssertEqual(rows.count,3)
        let target="00000000-0000-4000-8000-000000000210"
        XCTAssertEqual(rows.first{$0.id==target}?.row.amount,"200")
        let send=try await service.authorizeDetailSendFromNativeView(read)
        let stale=try await service.previewDetailInference(send,from:"2024-02-01",until:"2024-03-01",selected:[target])
        try await receive([sample.operations[2]],after:2)
        do{_ = try await service.confirmDetailInferenceFromNativeView(stale);XCTFail("feed version changed before send")}catch{}
        let read2=try await service.authorizeDetailReadFromNativeView(access:access)
        let send2=try await service.authorizeDetailSendFromNativeView(read2)
        let current=try await service.previewDetailInference(send2,from:"2024-02-01",until:"2024-03-01",selected:[target])
        XCTAssertEqual(current.rows.map(\.amount),["210"])
        _ = try await service.confirmDetailInferenceFromNativeView(current)
        let calls=await recorder.calls
        XCTAssertEqual(calls.count,1)
        let raw=String(decoding:try JSONEncoder().encode(calls),as:UTF8.self)
        XCTAssertFalse(raw.contains(target));XCTAssertFalse(raw.contains("bank"));XCTAssertFalse(raw.contains("food"))
    }

}
#endif