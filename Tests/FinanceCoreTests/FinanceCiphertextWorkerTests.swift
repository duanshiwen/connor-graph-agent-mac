#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore
final class FinanceCiphertextWorkerTests:XCTestCase {
    #if os(macOS)
    @MainActor func testSystemWindowRevocationCancelsBeforeLatePagePersistence() async throws {
        let scope=FinanceSession.Scope(owner:"42",device:UUID().uuidString.lowercased(),session:"isolated",epoch:"1",generation:1)
        let transport=SyntheticFinancePull(scope:scope,signer:Curve25519.Signing.PrivateKey()) {request in
            if request.method=="POST" {
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","epoch":"1","challenge":UUID().uuidString.lowercased()]])
            }
            await MainActor.run {FinanceBackgroundRuntime.revoke()}
            return Data(#"{"code":0,"data":{"records":[],"nextCursor":"0","highWater":"0","hasMore":false}}"#.utf8)
        }
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worker=FinanceCiphertextWorker(transport:transport,file:file,storageKey:SymmetricKey(size:.bits256),allowed:{true})
        FinanceBackgroundRuntime.install(worker)
        let completed=await FinanceBackgroundRuntime.performWindow()
        XCTAssertFalse(completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
        FinanceBackgroundRuntime.revoke()
    }
    #endif

    func testCancelledPageReplyCannotCreateAStagingFile() async throws {
        let scope=FinanceSession.Scope(owner:"42",device:UUID().uuidString.lowercased(),session:"isolated",epoch:"1",generation:1)
        let transport=SyntheticFinancePull(scope:scope,signer:Curve25519.Signing.PrivateKey()) { request in
            if request.method=="POST" {
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","epoch":"1","challenge":UUID().uuidString.lowercased()]])
            }
            withUnsafeCurrentTask {$0?.cancel()}
            return Data(#"{"code":0,"data":{"records":[],"nextCursor":"0","highWater":"0","hasMore":false}}"#.utf8)
        }
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let worker=FinanceCiphertextWorker(transport:transport,file:file,storageKey:SymmetricKey(size:.bits256),allowed:{true})
        let task=Task {try await worker.receive()}
        do {try await task.value;XCTFail("cancelled reply persisted") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
    }

    func testBackgroundStagesOnlyCiphertextAndReopensWithoutLedgerKey() async throws {
        let scope=FinanceSession.Scope(owner:"42",device:UUID().uuidString.lowercased(),session:"isolated",epoch:"1",generation:1)
        let transport=SyntheticFinancePull(scope:scope,signer:Curve25519.Signing.PrivateKey()) { request in
            if request.method=="POST" {
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","epoch":"1","challenge":UUID().uuidString.lowercased()]])
            }
            XCTAssertNotNil(request.headers["X-Finance-Signature"])
            return Data(#"{"code":0,"data":{"records":[],"nextCursor":"0","highWater":"0","hasMore":false}}"#.utf8)
        }
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:file)}
        let key=SymmetricKey(size:.bits256)
        let worker=FinanceCiphertextWorker(transport:transport,file:file,storageKey:key,allowed:{true})
        try await worker.receive()
        let first=try Data(contentsOf:file)
        XCTAssertNil(String(data:first,encoding:.utf8))
        try await FinanceCiphertextWorker(transport:transport,file:file,storageKey:key,allowed:{true}).receive()
        let denied=FinanceCiphertextWorker(transport:transport,file:file,storageKey:key,allowed:{false})
        let before=try Data(contentsOf:file)
        do {try await denied.receive();XCTFail("revoked worker wrote") } catch {}
        XCTAssertEqual(try Data(contentsOf:file),before)
    }
}
#endif