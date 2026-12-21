#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class EntityRedeliveryTests:XCTestCase,@unchecked Sendable {
    func testPendingAndReceivedCopiesRequireOriginalBytes() async throws {
        let url=try XCTUnwrap(Bundle.module.url(forResource:"entity-stream-v1",withExtension:"json"))
        let sample=try JSONDecoder().decode(EntityStreamTests.Sample.self,from:Data(contentsOf:url))
        let body=try JSONEncoder().encode(sample.operations[0])
        let book=sample.operations[0].book_id
        let padded=body+Data([32])
        XCTAssertEqual(try EntityStream.parse(body,book:book),try EntityStream.parse(padded,book:book))
        let signer=Curve25519.Signing.PrivateKey()
        let content=SymmetricKey(size:.bits256)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        for local in [false,true] {
            let file=root.appendingPathComponent(financeID())
            let device=financeID(),master=SymmetricKey(size:.bits256),source=SymmetricKey(size:.bits256)
            func open() throws -> (FinanceService,ImportSendAccess) {
                let scope=FinanceSession.Scope(owner:"42",device:device,session:financeID(),epoch:"1",generation:1)
                let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
                let seed=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"],bookID:book)
                let service=FinanceService(isolated:seed,file:file,session:session,sourceKey:source,testKey:master)
                let access=ImportSendAccess(session:session,book:book,signingKey:signer.publicKey.rawRepresentation,
                                            enabled:true,version:1,keys:["1":content])
                return (service,access)
            }
            let (service,access)=try open()
            func receive(_ raw:Data,_ after:Int) async throws {
                let packet=try FinanceRecord.seal(raw,owner:"42",epoch:"1",version:"1",key:content)
                let n=String(after+1)
                let item=FinanceInbox.Delivery(cursor:n,deviceId:financeID(),recordId:packet.recordId,envelope:packet.envelope)
                let page=FinanceInbox.Page(records:[item],nextCursor:n,highWater:n,hasMore:false)
                try await service.receivePage(scope:service.session.scope,after:String(after),data:JSONEncoder().encode(page))
            }
            if local {
                let ticket=try await service.prepareEntity(body,access:access)
                _=try await service.confirmEntity(ticket.ticket,access:access)
            } else { try await receive(padded,0) }
            try await receive(local ? body : padded,local ? 0 : 1)
            _=try await service.inspectEntities(access)
            if local {
                let record=try FinanceRecord.seal(padded,owner:"42",epoch:"1",version:"1",key:content)
                let incoming=FinanceInbox.Delivery(cursor:"2",deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)
                let page=try JSONEncoder().encode(FinanceInbox.Page(records:[incoming],nextCursor:"2",highWater:"2",hasMore:false))
                let scope=service.session.scope
                let client=SyntheticFinancePull(scope:scope,signer:signer) { request in
                    if request.path.hasSuffix("/challenge") {
                        return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","epoch":"1","challenge":financeID()]])
                    }
                    guard request.path.hasSuffix("/lookup") else { XCTFail(); throw FinanceError.denied }
                    try await service.receivePage(scope:scope,after:"1",data:page)
                    return Data(#"{"code":0,"data":{"records":[]}}"#.utf8)
                }
                do { _=try await service.sendEntity(access:access,transport:client);XCTFail() } catch FinanceError.stale {}
            } else { try await receive(body,2) }
            do { _=try await service.inspectEntities(access);XCTFail() } catch FinanceError.duplicate {}
            await service.lock()
            let (next,grant)=try open()
            let inbox=try await next.inboxSnapshot()
            XCTAssertEqual(inbox.pendingEntities?[book]?.count ?? 0,local ? 1:0)
            do { _=try await next.inspectEntities(grant);XCTFail() } catch FinanceError.duplicate {}
            if local {
                do { _=try await next.reviewEntityDelivery(limit:1,access:grant);XCTFail() } catch FinanceError.duplicate {}
            }
        }
    }
}
#endif
