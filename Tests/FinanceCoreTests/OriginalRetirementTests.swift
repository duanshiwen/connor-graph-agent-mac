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
        var registry=OriginalRetirement.State()
        for marker in [kept,removed,kept] {try registry.add(marker)}
        XCTAssertEqual(registry.markers.count,2)
        XCTAssertFalse(OriginalRetirement.keep(registry.forBlob(kept.blob),device:kept.device))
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
        let noFilesPreview=try await service.beginLocalBackup(includingOriginals:false)
        let review=try await service.reviewOriginalRetirement(document.id,action:"delete",access:access)
        try await service.confirmOriginalRetirement(review.ticket,access:access)
        do {_ = try await service.confirmLocalBackup(id:noFilesPreview.id,reentered:noFilesPreview.material);XCTFail("old backup preview used after retirement")}catch{}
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
        let export=try await service.beginOriginalExport(document.id)
        let exported=try await service.confirmOriginalExport(export.id,reentered:export.material)
        let decoded=try BackupContainer.open(exported,material:export.material)
        XCTAssertTrue(decoded.starts(with:Data("CNFO0001".utf8)))
        XCTAssertFalse(String(decoding:decoded,as:UTF8.self).contains(document.id))
        let row=Posting(id:financeID(),business_date:"2024-02-29",entries:try [Entry("food",10),Entry("bank",-10)])
        let addition=try await service.prepare(.init(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
            changes:[.init(txID:row.id,parent:nil,replacement:row)]))
        _ = try await service.confirmFromNativeView(addition)
        let localLink=try await service.prepareOriginalLink(document.id,transaction:row.id,attaching:true)
        _ = try await service.confirmFromNativeView(localLink)
        let view=try await service.snapshot()
        XCTAssertNotNil(view.originalLinks[document.id]?[row.id])
        do {_ = try await service.preparePartTransfer(document.id,upload:true,activeDeviceKey:Data(repeating:2,count:32),access:access);XCTFail("retired id uploaded")}catch{}
        let registry=try OriginalRetirement.Store(scope:scope,book:journal.bookID,source:source)
        try registry.update {state in
            try state.add(.init(owner:scope.owner,epoch:scope.epoch,book:journal.bookID,blob:document.id,
                action:"local",device:financeID(),command:financeID()))
        }
        do {_ = try await service.readOriginal(document.id);XCTFail("conflicting source kept original")}catch{}
        let deletion=try await service.reviewOriginalRetirement(document.id,action:"delete",access:access)
        try await service.confirmOriginalRetirement(deletion.ticket,access:access)
        XCTAssertTrue(try registry.read().forBlob(document.id).contains{$0.action=="delete"})
    }
    func testAllReferencesAreListedAndChangedReferencesInvalidateConfirmation() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        var transactions=[String]()
        for _ in 0..<2 {
            let row=Posting(id:financeID(),business_date:"2024-02-29",entries:try [Entry("food",10),Entry("bank",-10)])
            transactions.append(row.id)
            _ = try journal.apply(.init(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                changes:[.init(txID:row.id,parent:nil,replacement:row)]),sync:false)
        }
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:SymmetricKey(size:.bits256))
        let access=ImportSendAccess(session:session,book:journal.bookID,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":SymmetricKey(size:.bits256)])
        let bytes=Data("synthetic shared receipt".utf8)
        let document=try await service.prepareOriginal(bytes)
        try await service.confirmOriginal(document.id)
        for id in transactions {
            let preview=try await service.prepareOriginalLink(document.id,transaction:id,attaching:true)
            _ = try await service.confirmFromNativeView(preview)
        }
        let review=try await service.reviewOriginalRetirement(document.id,action:"delete",access:access)
        XCTAssertEqual(review.references.count,2)
        let changed=try await service.prepareOriginalLink(document.id,transaction:transactions[0],attaching:false)
        _ = try await service.confirmFromNativeView(changed)
        do {try await service.confirmOriginalRetirement(review.ticket,access:access);XCTFail("changed references accepted")}catch{}
        let actual=try await service.readOriginal(document.id)
        XCTAssertEqual(actual,bytes)
    }

    func testPeerRetirementWinsBeforeOrAfterOldManifestAndPageReplay() async throws {
        for reverse in [false,true] {
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            defer {try? FileManager.default.removeItem(at:folder)}
            let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
            let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
            let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
            let content=SymmetricKey(size:.bits256),source=SymmetricKey(size:.bits256),peer=financeID()
            let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source)
            let access=ImportSendAccess(session:session,book:journal.bookID,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])
            let blobScope=try FinanceBlob.Scope(owner:"42",epoch:"1",version:"1")
            let package=try FinanceBlob.seal(Data("synthetic peer raw file".utf8),scope:blobScope,contentKey:source)
            var receiver=try FinanceBlob.Receiver(blobId:package.blobId,sealedMetadata:package.sealedMetadata,scope:blobScope,contentKey:source)
            for part in package.parts {try receiver.receive(part)}
            let old=try receiver.sealManifest(book:journal.bookID,content:content)
            let marker=OriginalRetirement(owner:"42",epoch:"1",book:journal.bookID,blob:package.blobId,action:"delete",device:peer,command:financeID())
            let removal=try FinanceRecord.seal(marker.raw,owner:"42",epoch:"1",version:"1",key:content)
            let packets=reverse ? [removal,old]:[old,removal]
            let rows=try packets.enumerated().map {index,record -> [String:Any] in
                ["cursor":String(index+1),"deviceId":peer,"recordId":record.recordId,
                 "envelope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(record.envelope))]
            }
            let page=try JSONSerialization.data(withJSONObject:["records":rows,"nextCursor":"2","highWater":"2","hasMore":false])
            for _ in 0..<2 {
                try await service.receivePage(scope:scope,after:"0",data:page)
                let view=try await service.inspectEntities(access)
                XCTAssertTrue(view.originalOffers.isEmpty)
                do {_ = try await service.prepareManifestDownload(old,activeDeviceKey:Data(repeating:2,count:32),access:access);XCTFail("old manifest revived") }catch{}
            }
        }
    }

    private final class TestClock:@unchecked Sendable {
        let lock=NSLock()
        var instant=ContinuousClock.now
        func read()->ContinuousClock.Instant {lock.withLock{instant}}
        func expire(){lock.withLock{instant=instant.advanced(by:.seconds(301))}}
    }
    func testExpiredOrReplacedAuthorityCannotRetireTheOriginal() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let clock=TestClock(),source=SymmetricKey(size:.bits256),content=SymmetricKey(size:.bits256)
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,now:{clock.read()})
        func grant()->ImportSendAccess {.init(session:session,book:journal.bookID,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])}
        let bytes=Data("synthetic expiry authority".utf8)
        let document=try await service.prepareOriginal(bytes)
        try await service.confirmOriginal(document.id)
        let original=grant(),replacement=grant()
        let first=try await service.reviewOriginalRetirement(document.id,action:"delete",access:original)
        do {try await service.confirmOriginalRetirement(first.ticket,access:replacement);XCTFail("replaced authority used old review")}catch{}
        let second=try await service.reviewOriginalRetirement(document.id,action:"delete",access:original)
        clock.expire()
        do {try await service.confirmOriginalRetirement(second.ticket,access:original);XCTFail("expired review used")}catch{}
        let third=try await service.reviewOriginalRetirement(document.id,action:"delete",access:original)
        original.revoke()
        do {try await service.confirmOriginalRetirement(third.ticket,access:original);XCTFail("revoked review used")}catch{}
        let actual=try await service.readOriginal(document.id)
        XCTAssertEqual(actual,bytes)
    }

    private actor ReclaimRelay {
        let device:String
        let signer:Curve25519.Signing.PublicKey
        var token:String?
        var packet:FinanceRecord?
        var pushes=0,deletes=0
        init(_ device:String,_ key:Curve25519.Signing.PublicKey){self.device=device;self.signer=key}
        func reply(_ request:SyntheticFinancePull.Request) throws -> Data {
            func result(_ data:[String:Any]) throws -> Data {try JSONSerialization.data(withJSONObject:["code":0,"data":data])}
            if request.path.hasSuffix("challenge") {
                token=financeID()
                return try result(["userId":"42","epoch":"1","challenge":token!])
            }
            let challenge=try XCTUnwrap(token);token=nil
            XCTAssertEqual(request.headers["X-Finance-Challenge"],challenge)
            let hash=SHA256.hash(data:request.body).map{String(format:"%02x",$0)}.joined()
            let proof=["finance_v1","42","1",device,challenge,request.method,request.path,hash].joined(separator:"\n")
            let signature=try XCTUnwrap(Data(base64Encoded:request.headers["X-Finance-Signature"] ?? ""))
            XCTAssertTrue(signer.isValidSignature(signature,for:Data(proof.utf8)))
            if request.method=="DELETE" {
                deletes+=1
                if deletes==1 {throw SyntheticFinancePull.Failure.transient}
                return try result(["deleted":true])
            }
            if request.path.hasSuffix("lookup") {
                guard let packet else {return try result(["records":[]])}
                let e=packet.envelope
                let raw=Data(#"{"alg":"\#(e.alg)","keyVersion":"\#(e.keyVersion)","nonce":"\#(e.nonce)","ciphertext":"\#(e.ciphertext)"}"#.utf8)
                return try result(["records":[["recordId":packet.recordId,"cursor":"1","digest":Data(SHA256.hash(data:raw)).base64EncodedString()]]])
            }
            if request.path.hasSuffix("push") {
                struct Push:Decodable {let records:[FinanceRecord]}
                let incoming=try XCTUnwrap(JSONDecoder().decode(Push.self,from:request.body).records.first)
                if let packet {XCTAssertEqual(incoming,packet)} else {packet=incoming}
                pushes+=1
                return try result(["results":[["recordId":incoming.recordId,"status":"accepted","cursor":"1"]]])
            }
            if request.method=="GET" {
                let after=request.path.contains("after=1")
                var records=[[String:Any]]()
                if let packet,!after {
                    let envelope=try JSONSerialization.jsonObject(with:JSONEncoder().encode(packet.envelope))
                    records=[["cursor":"1","deviceId":device,"recordId":packet.recordId,"envelope":envelope]]
                }
                return try result(["records":records,"nextCursor":"1","highWater":"1","hasMore":false])
            }
            throw FinanceError.invalid
        }
    }
    func testLostDeleteReceiptRetriesOriginalMarkerAndBlobAfterReopen() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let source=SymmetricKey(size:.bits256),master=SymmetricKey(size:.bits256),content=SymmetricKey(size:.bits256)
        let signing=Curve25519.Signing.PrivateKey()
        let relay=ReclaimRelay(scope.device,signing.publicKey)
        let client=SyntheticFinancePull(scope:scope,signer:signing) {try await relay.reply($0)}
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        func access(_ host:FinanceService)->ImportSendAccess {
            .init(session:host.session,book:journal.bookID,signingKey:signing.publicKey.rawRepresentation,enabled:true,version:1,keys:["1":content])
        }
        let document=try await service.prepareOriginal(Data("synthetic explicit removal".utf8))
        try await service.confirmOriginal(document.id)
        let grant=access(service)
        let review=try await service.reviewOriginalRetirement(document.id,action:"delete",access:grant)
        try await service.confirmOriginalRetirement(review.ticket,access:grant)
        do {try await service.retryOriginalRetirements(access:access(service),transport:client);XCTFail("lost receipt confirmed")}catch{}
        let reopened=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        try await reopened.retryOriginalRetirements(access:access(reopened),transport:client)
        let pushes=await relay.pushes,deletes=await relay.deletes
        XCTAssertEqual(pushes,1);XCTAssertEqual(deletes,2)
        let state=try OriginalRetirement.Store(scope:scope,book:journal.bookID,source:source).read()
        XCTAssertTrue(try XCTUnwrap(state.pending.first).remoteDeleted)
        XCTAssertEqual(state.pending.count,1)
    }

    func testRetirementAppliesPastUnknownOldKeyBusinessPrefix() async throws {
        struct Sample:Decodable {let book:String;let operations:[EntityStream.Edit]}
        let url=try XCTUnwrap(Bundle.module.url(forResource:"entity-ledger-v1",withExtension:"json"))
        let sample=try JSONDecoder().decode(Sample.self,from:Data(contentsOf:url))
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer{try? FileManager.default.removeItem(at:folder)}
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"],bookID:sample.book)
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let source=SymmetricKey(size:.bits256),master=SymmetricKey(size:.bits256),old=SymmetricKey(size:.bits256),current=SymmetricKey(size:.bits256)
        let service=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        let document=try await service.prepareOriginal(Data("synthetic old local original".utf8))
        try await service.confirmOriginal(document.id)
        let peer=financeID()
        let marker=OriginalRetirement(owner:"42",epoch:"1",book:sample.book,blob:document.id,action:"delete",device:peer,command:financeID())
        let records=try [FinanceRecord.seal(JSONEncoder().encode(sample.operations[0]),owner:"42",epoch:"1",version:"1",key:old),
            FinanceRecord.seal(marker.raw,owner:"42",epoch:"1",version:"2",key:current)]
        let rows=try records.enumerated().map {index,record -> [String:Any] in
            ["cursor":String(index+1),"deviceId":peer,"recordId":record.recordId,
             "envelope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(record.envelope))]
        }
        let access=ImportSendAccess(session:session,book:sample.book,signingKey:Data(repeating:2,count:32),enabled:true,version:2,keys:["2":current])
        try await service.bindRetirementAccess(access)
        try await service.receivePage(scope:scope,after:"0",data:JSONSerialization.data(withJSONObject:["records":rows,"nextCursor":"2","highWater":"2","hasMore":false]))
        do{_ = try await service.readOriginal(document.id);XCTFail("old missing key blocked the later deletion")}catch{}
        do{_ = try await service.inspectEntities(access);XCTFail("unknown old business key was ignored")}catch{}
        let reopened=FinanceService(isolated:journal,file:folder.appendingPathComponent("book"),session:session,sourceKey:source,testKey:master)
        do{_ = try await reopened.readOriginal(document.id);XCTFail("old original revived after reopen")}catch{}
        let state=try OriginalRetirement.Store(scope:scope,book:sample.book,source:source).read()
        XCTAssertEqual(state.forBlob(document.id),[marker])
    }

}
#endif