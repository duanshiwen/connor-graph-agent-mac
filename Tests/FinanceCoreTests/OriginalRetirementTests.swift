#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class OriginalRetirementTests:XCTestCase,@unchecked Sendable {
    func testGoldenStrictNamespaceAndDeletePriority() throws {
        struct Golden:Decodable {let delete:[String];let local:[String]}
        let url=try XCTUnwrap(Bundle.module.url(forResource:"original-retirement-v1",withExtension:"json"))
        let golden=try JSONDecoder().decode(Golden.self,from:Data(contentsOf:url))
        let removed=try OriginalRetirement.decode(JSONEncoder().encode(golden.delete))
        let kept=try OriginalRetirement.decode(JSONEncoder().encode(golden.local))
        XCTAssertTrue(OriginalRetirement.keep([kept],device:kept.device))
        for list in [[removed,kept],[kept,removed],[kept,removed,kept]] {XCTAssertFalse(OriginalRetirement.keep(list,device:kept.device))}
        var bad=golden.delete;bad[1]="042"
        XCTAssertThrowsError(try OriginalRetirement.decode(JSONEncoder().encode(bad)))
        bad=golden.delete;bad[4]="00000000-0000-0000-0000-000000000000"
        XCTAssertThrowsError(try OriginalRetirement.decode(JSONEncoder().encode(bad)))
        XCTAssertThrowsError(try OriginalRetirement.decode(Data(repeating:32,count:4097)))
    }
    func testConfirmedDeleteSurvivesReopenAndOldWritableBackup() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let source=SymmetricKey(size:.bits256),master=SymmetricKey(size:.bits256),content=SymmetricKey(size:.bits256)
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        let access=ImportSendAccess(session:session,book:journal.bookID,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])
        let bytes=Data("synthetic original with multiple historical references".utf8)
        let document=try await service.prepareOriginal(bytes)
        try await service.confirmOriginal(document.id)
        let backup=try await service.beginLocalBackup(includingOriginals:true)
        let archive=try await service.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let cancelled=try await service.reviewOriginalRetirement(document.id,action:"delete",access:access)
        await service.cancelOriginalRetirement(cancelled.ticket)
        do {try await service.confirmOriginalRetirement(cancelled.ticket,access:access);XCTFail("cancelled approval used")}catch{}
        let retained=try await service.readOriginal(document.id)
        XCTAssertEqual(retained,bytes)
        let review=try await service.reviewOriginalRetirement(document.id,action:"delete",access:access)
        try await service.confirmOriginalRetirement(review.ticket,access:access)
        do {_ = try await service.readOriginal(document.id);XCTFail("deleted original read")}catch{}
        let reopened=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        do {_ = try await reopened.readOriginal(document.id);XCTFail("reopen revived original")}catch{}
        let branches=try WritableBranches(session:session,root:folder.appendingPathComponent("branches"),master:master,book:journal.bookID)
        let old=try await branches.prepare(archive,material:backup.material)
        try await branches.confirm(old.token)
        let restored=try await branches.current()
        do {_ = try await restored.readOriginal(document.id);XCTFail("old archive revived original")}catch{}
    }
    func testOnlyFullSourceLocalCopyRemainsReadableAndCannotUpload() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let source=SymmetricKey(size:.bits256),master=SymmetricKey(size:.bits256),content=SymmetricKey(size:.bits256)
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        let access=ImportSendAccess(session:session,book:journal.bookID,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])
        let bytes=Data("synthetic complete original".utf8)
        let document=try await service.prepareOriginal(bytes)
        try await service.confirmOriginal(document.id)
        let review=try await service.reviewOriginalRetirement(document.id,action:"local",access:access)
        try await service.confirmOriginalRetirement(review.ticket,access:access)
        let retained=try await service.readOriginal(document.id)
        XCTAssertEqual(retained,bytes)
        do {_ = try await service.preparePartTransfer(document.id,upload:true,activeDeviceKey:Data(repeating:2,count:32),access:access);XCTFail("retired id uploaded")}catch{}
        let registry=try OriginalRetirement.Store(scope:scope,book:journal.bookID,source:source)
        try registry.update {state in
            try state.add(.init(owner:scope.owner,epoch:scope.epoch,book:journal.bookID,blob:document.id,
                action:"local",device:financeID(),command:financeID()))
        }
        do {_ = try await service.readOriginal(document.id);XCTFail("conflicting source kept original")}catch{}
    }
}
#endif