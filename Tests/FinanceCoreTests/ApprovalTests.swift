#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit
import XCTest
@testable import FinanceCore

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    func advance() { lock.withLock { instant += .seconds(300) } }
    func read() -> ContinuousClock.Instant { lock.withLock { instant } }
}

final class ApprovalTests: XCTestCase, @unchecked Sendable {
    func testStorageGenerationIsolation() throws {
        func binding(_ owner: String, _ epoch: String) throws -> Data {
            let scope = FinanceSession.Scope(owner: owner, device: "d", session: "s", epoch: epoch, generation: 1)
            return try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true).storageBinding
        }
        let old = try binding("42", "1")
        XCTAssertEqual(old, Data(SHA256.hash(data: Data("finance_v1/local/42".utf8))))
        let next = try binding("42", "2")
        XCTAssertNotEqual(next, old)
        XCTAssertNotEqual(next, try binding("2/42", "1"))
        XCTAssertNotEqual(next, try binding("43", "2"))
        XCTAssertNotEqual(next, try binding("42", "3"))
        let key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(Data("test".utf8), using: key, authenticating: old)
        XCTAssertThrowsError(try AES.GCM.open(box, using: key, authenticating: next))
        for invalid in ["", "0", "-1", "01", "+1", " 1", "1.0", "9223372036854775808"] {
            XCTAssertThrowsError(try binding("42", invalid))
        }
    }

    func testNativeQueryStaysPrivateAcrossAuthorizedPages() async throws {
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:file) }
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"private":.expense],liquid:["bank"])
        for n:Int64 in [123,456] {
            let entry=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("private",n),Entry("bank",-n)])
            let mutation=Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                                  changes:[Revision(txID:entry.id,parent:nil,replacement:entry)])
            _=try journal.apply(mutation,sync:false)
        }
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let service=FinanceService(isolated:journal,file:file,session:session)
        let grant=try await service.authorizeSummaryFromNativeView(scope:scope,book:journal.bookID)
        func source(_ tool:String) -> NativeRead {
            NativeRead(tool:"finance."+tool,alias:"bk",from:"2024-02-29",until:"2024-03-01",accounts:["a":"bank"],
                       categories:["c":"private"],preference:"category",metrics:["expense","cash_flow"])
        }
        let raw=#"{"tool":"finance.transactions","arguments":{"book_id":"bk","limit":1,"filters":{"from":"2024-02-29","to_exclusive":"2024-03-01","category_ids":["c"]}}}"#
        for bad in [raw.replacingOccurrences(of:":1,",with:":51,"),raw.replacingOccurrences(of:":1,",with:":1.0,"),
                    raw.replacingOccurrences(of:"\"c\"",with:"\"private\""),raw.replacingOccurrences(of:"\"bk\"",with:"\"bk\",\"book_id\":\"bk\"")] {
            let token=try await service.authorizeReadFromNativeView(source("transactions"),grant:grant,revision:2)
            let status=await service.requestNativeRead(Data(bad.utf8),grant:token)
            XCTAssertEqual(status.status,"DENIED")
        }
        let token=try await service.authorizeReadFromNativeView(source("transactions"),grant:grant,revision:2)
        let card=await service.requestNativeRead(Data(raw.utf8),grant:token)
        let page=try await service.openNativeRead(XCTUnwrap(card.card_ref),grant:token)
        let cursor=try XCTUnwrap(page.next)
        let next=Data(raw.replacingOccurrences(of:"\"limit\"",with:"\"cursor\":\""+cursor+"\",\"limit\"").utf8)
        let denied=await service.requestNativeRead(next,grant:token)
        XCTAssertEqual(denied.status,"DENIED")
        try await service.authorizeNextRead(cursor,grant:token)
        let tail=await service.requestNativeRead(next,grant:token)
        let last=try await service.openNativeRead(XCTUnwrap(tail.card_ref),grant:token)
        XCTAssertNil(last.next)
        XCTAssertEqual(page.lines.count,2)
        XCTAssertEqual(last.lines.count,2)
        for (name,arguments,line) in [
            ("context","{}","分类 c"),
            ("preference.list",#"{"scope":"category"}"#,"c"),
            ("summary",#"{"book_id":"bk","from":"2024-02-29","to_exclusive":"2024-03-01","metrics":["expense","cash_flow"],"group_by":"none","filters":{}}"#,"费用 579")
        ] {
            let key=try await service.authorizeReadFromNativeView(source(name),grant:grant,revision:2)
            let body=Data("{\"tool\":\"finance.\(name)\",\"arguments\":\(arguments)}".utf8)
            let reply=await service.requestNativeRead(body,grant:key)
            let json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(reply)) as? [String:String]
            XCTAssertEqual(json?.count,3)
            let result=try await service.openNativeRead(XCTUnwrap(reply.card_ref),grant:key)
            XCTAssertTrue(result.lines.contains(line))
        }
        let pending=try await service.authorizeReadFromNativeView(source("transactions"),grant:grant,revision:2)
        let reply=await service.requestNativeRead(Data(raw.utf8),grant:pending)
        await service.revokeSummaryAccess()
        do { _=try await service.openNativeRead(XCTUnwrap(reply.card_ref),grant:pending);XCTFail() } catch {}
    }

    func testProtectedSummaryChannel() async throws {
        let marker = "PRIVATE_finance_123456"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                              accounts: ["bank": .asset, marker: .expense], liquid: ["bank"])
        let book = journal.bookID
        let entry = try Posting(id: "tx", business_date: "2024-02-29",
                                entries: [Entry(marker, 98071), Entry("bank", -98071)], note: marker)
        let first = Mutation(requestID: financeID(), bookID: book, currency: .CNY,
                             changes: [Revision(txID: "tx", parent: nil, replacement: entry)])
        let head = try journal.apply(first, sync: false)
        let clock = TestClock()
        let scope = FinanceSession.Scope(owner: marker, device: "d", session: "s", epoch: "1", generation: 1)
        let other = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: journal, file: file, session: session, now: { clock.read() })
        func check(_ response: FinanceService.SummaryStatus, _ expected: String) throws {
            let data = try JSONEncoder().encode(response)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            XCTAssertEqual(obj["status"], expected)
            let raw = String(decoding: data, as: UTF8.self)
            for secret in [marker, "98071", book] { XCTAssertFalse(raw.contains(secret)) }
            if expected == "READY" {
                XCTAssertEqual(Set(obj.keys), ["status","action","card_ref"])
                XCTAssertEqual(obj["action"], "finance.summary")
                let id = try XCTUnwrap(UUID(uuidString: obj["card_ref"] ?? ""))
                XCTAssertEqual(id.uuidString.lowercased(), obj["card_ref"])
                XCTAssertEqual(id.uuid.6 >> 4, 4)
            } else { XCTAssertEqual(obj.count, 1) }
        }
        try check(await service.requestSummary(scope: scope, book: book, grant: nil), "SCOPE_DENIED")
        let grant = try await service.authorizeSummaryFromNativeView(scope: scope, book: book)
        try check(await service.requestSummary(scope: other, book: book, grant: grant), "SCOPE_DENIED")
        try check(await service.requestSummary(scope: scope, book: marker, grant: grant), "SCOPE_DENIED")
        let reads = await service.summaryReads
        XCTAssertEqual(reads, 0)
        async let a = service.requestSummary(scope: scope, book: book, grant: grant)
        async let b = service.requestSummary(scope: scope, book: book, grant: grant)
        let pair = await (a, b)
        try check(pair.0, "READY")
        try check(pair.1, "READY")
        XCTAssertNotEqual(pair.0.card_ref, pair.1.card_ref)
        let ref = try XCTUnwrap(pair.0.card_ref)
        let report = try await service.summaryForNativeView(ref, scope: scope, book: book, grant: grant)
        XCTAssertEqual(report.categories[marker], 98071)
        do { _ = try await service.summaryForNativeView(ref, scope: other, book: book, grant: grant); XCTFail() }
        catch FinanceError.denied {}
        clock.advance()
        do { _ = try await service.summaryForNativeView(ref, scope: scope, book: book, grant: grant); XCTFail() }
        catch FinanceError.denied {}
        let issued = await service.requestSummary(scope: scope, book: book, grant: grant)
        let id = try XCTUnwrap(issued.card_ref)
        let undo = Mutation(requestID: financeID(), bookID: book, currency: .CNY,
                            changes: [Revision(txID: "tx", parent: head, replacement: nil)])
        let preview = try await service.prepare(undo)
        _ = try await service.confirmFromNativeView(preview)
        do { _ = try await service.summaryForNativeView(id, scope: scope, book: book, grant: grant); XCTFail() }
        catch FinanceError.denied {}
        let last = await service.requestSummary(scope: scope, book: book, grant: grant)
        let revoked = try XCTUnwrap(last.card_ref)
        await service.revokeSummaryAccess()
        do { _ = try await service.summaryForNativeView(revoked, scope: scope, book: book, grant: grant); XCTFail() }
        catch FinanceError.denied {}
        try check(await service.requestSummary(scope: scope, book: book, grant: grant), "SCOPE_DENIED")
        let replacement = try await service.authorizeSummaryFromNativeView(scope: scope, book: book)
        await service.failSummaryForTesting(marker)
        try check(await service.requestSummary(scope: scope, book: book, grant: replacement), "UNAVAILABLE")
        session.revoke()
        try check(await service.requestSummary(scope: scope, book: book, grant: replacement), "LOCKED")
    }

    func testNativeConfirmation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                             accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let clock = TestClock()
        func service(_ owner: String, generation: UInt64 = 1, writable: Bool = true) throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: owner, device: "device", session: "s", epoch: "1",
                                             generation: generation)
            let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: writable)
            return FinanceService(isolated: sample, file: file, session: access, now: { clock.read() })
        }
        func command(_ amount: Int64) throws -> Mutation {
            let tx = try Posting(id: "lunch", business_date: "2026-12-13",
                                 entries: [Entry("food", amount), Entry("bank", -amount)])
            return Mutation(requestID: "request", bookID: sample.bookID, currency: .CNY,
                            changes: [Revision(txID: tx.id, parent: nil, replacement: tx)])
        }
        let a = try service("a")
        let request = try command(1)
        let p = try await a.prepare(request)
        for other in [try service("b"), try service("a", generation: 2)] {
            do { _ = try await other.confirmFromNativeView(p); XCTFail() } catch FinanceError.stale {}
        }
        do { _ = try await service("a", writable: false).prepare(request); XCTFail() }
        catch FinanceError.denied {}
        clock.advance()
        do { _ = try await a.confirmFromNativeView(p); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await a.prepare(request)
        await a.cancel()
        do { _ = try await a.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let old = try await a.prepare(command(2))
        let current = try await a.prepare(request)
        do { _ = try await a.confirmFromNativeView(old); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        async let first = a.confirmFromNativeView(current)
        async let second = a.confirmFromNativeView(current)
        let pair = try await (first, second)
        XCTAssertEqual(pair.0, pair.1)
        let journal = try await a.snapshot()
        XCTAssertEqual(journal.history.count, 1)
        let reopened = FinanceService(isolated: journal, file: file, session: try service("a", generation: 2).session)
        let result = try await reopened.receipt(for: request)
        XCTAssertEqual(result, pair.0)
        do { _ = try await reopened.receipt(for: command(2)); XCTFail() } catch FinanceError.duplicate {}
        a.session.revoke()
        do { _ = try await a.confirmFromNativeView(current); XCTFail() } catch FinanceError.locked {}
        do { _ = try await a.snapshot(); XCTFail() } catch FinanceError.locked {}
    }
}
#endif
