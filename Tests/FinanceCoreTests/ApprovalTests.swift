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
