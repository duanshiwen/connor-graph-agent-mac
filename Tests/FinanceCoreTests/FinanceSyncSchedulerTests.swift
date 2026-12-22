#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

private actor SyncTrace {
    var values=[String]()
    func add(_ value:String) {values.append(value)}
}
@MainActor final class FinanceSyncSchedulerTests:XCTestCase {
    func testDeviceCheckPullMergeUploadAndFollowupOrder() async throws {
        let trace=SyncTrace()
        let scheduler=FinanceSyncScheduler(.init(authorized:{true},
            validateDevice:{await trace.add("device")},pull:{await trace.add("pull")},
            merge:{await trace.add("merge")},upload:{await trace.add("upload")},transient:{_ in false}))
        scheduler.signal(.backgroundWindow)
        for _ in 0..<100 where scheduler.running {try await Task.sleep(for:.milliseconds(10))}
        let values=await trace.values
        XCTAssertEqual(values,["device","pull","merge","upload","pull","merge"])
        XCTAssertFalse(scheduler.running)
    }
    func testAuthenticationFailurePausesUntilNewGrantAndNeverUploads() async throws {
        let trace=SyncTrace()
        let scheduler=FinanceSyncScheduler(.init(authorized:{true},
            validateDevice:{throw FinanceError.denied},pull:{await trace.add("pull")},
            merge:{await trace.add("merge")},upload:{await trace.add("upload")},transient:{_ in false}))
        scheduler.signal(.foreground)
        for _ in 0..<100 where scheduler.running {try await Task.sleep(for:.milliseconds(10))}
        XCTAssertTrue(scheduler.paused)
        scheduler.signal(.networkRestored)
        scheduler.signal(.refresh)
        let values=await trace.values
        XCTAssertEqual(values,[])
        XCTAssertFalse(scheduler.running)
    }
}
@MainActor extension FinanceSyncSchedulerTests {
    func testConcreteSignedPipelinePullsAndDoesNotStageAnEmptyOutbox() async throws {
        let scope=FinanceSession.Scope(owner:"42",device:UUID().uuidString.lowercased(),session:"isolated",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let local=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("book")
        let service=FinanceService(isolated:local,file:file,session:session)
        let signing=Curve25519.Signing.PrivateKey()
        let transport=SyntheticFinancePull(scope:scope,signer:signing) { request in
            if request.method=="POST" {
                XCTAssertTrue(request.path.hasSuffix("challenge"))
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","epoch":"1","challenge":UUID().uuidString.lowercased()]])
            }
            XCTAssertEqual(request.method,"GET")
            XCTAssertNotNil(request.headers["X-Finance-Signature"])
            return Data(#"{"code":0,"data":{"records":[],"nextCursor":"0","highWater":"0","hasMore":false}}"#.utf8)
        }
        let grant=try OngoingFinanceSync(service:service,book:local.bookID,transport:transport,
            activeDeviceKey:signing.publicKey.rawRepresentation,version:1,keys:["1":SymmetricKey(size:.bits256)],authorized:true)
        let pipeline=grant.pipeline()
        try await pipeline.validateDevice()
        try await pipeline.pull()
        try await pipeline.merge()
        try await pipeline.upload()
        try await pipeline.pull()
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath:directory.path).contains{$0.contains("send-")})
        grant.revoke()
        XCTAssertFalse(pipeline.authorized())
        do {try await pipeline.pull();XCTFail("revoked sync sent") }catch{}
    }
}

#endif