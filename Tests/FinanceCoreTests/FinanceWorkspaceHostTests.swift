#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

@MainActor
final class FinanceWorkspaceHostTests: XCTestCase {
    private func grant(_ owner: UInt = 42, writable: Bool = true, generation: UInt64 = 1) -> FinanceWorkspaceGrant {
        FinanceWorkspaceGrant(owner: owner, device: "device", session: "session", epoch: "1",
                              generation: generation, writable: writable)
    }

    nonisolated private static func isolated(_ session: FinanceSession) -> FinanceService {
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                              accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        return FinanceService(isolated: journal, file: FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),
                              session: session)
    }

    func testHostRevokesAndClearsDraft() async throws {
        let host = FinanceWorkspaceHost { Self.isolated($0) }
        let access = grant()
        XCTAssertFalse(access.matches(owner: nil, device: "device"))
        XCTAssertFalse(access.matches(owner: 42, device: "other"))
        let changes: [(FinanceWorkspaceGrant?, Bool, Bool)] = [
            (nil, true, true), (grant(43), true, true), (grant(writable: false), true, true),
            (grant(generation: 2), true, true), (access, false, true), (access, true, false)
        ]
        for (next, active, unlocked) in changes {
            try await host.unlock(access, active: true, unlocked: true)
            let model = try XCTUnwrap(host.model)
            await model.refresh()
            model.form.account = "bank"
            model.form.counterparty = "food"
            model.form.date = "2026-12-15"
            model.form.amount = "5.00"
            model.search = "synthetic"
            await model.prepare()
            XCTAssertNotNil(model.preview)
            host.reconcile(access, active: true, unlocked: true)
            XCTAssertTrue(host.isOpen)
            host.reconcile(next, active: active, unlocked: unlocked)
            XCTAssertFalse(host.isOpen)
            XCTAssertTrue(model.locked)
            XCTAssertNil(model.preview)
            XCTAssertNil(model.journal)
            XCTAssertEqual(model.form.amount, "")
            XCTAssertEqual(model.search, "")
            await model.refresh()
            XCTAssertNil(model.journal)
        }
    }

    func testCatalogueLifecycle() async throws {
        let host = FinanceWorkspaceHost()
        let key = SymmetricKey(size: .bits256)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: path) }
        host.injectBooks { try LocalBooks(session: $0, root: path, credential: key) }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "local-books-v1", withExtension: "json"))
        let values = try JSONDecoder().decode([LocalBooks.Profile].self, from: Data(contentsOf: url))
        try await host.unlockLocalBooks(grant(), active: true, unlocked: true)
        let books = try XCTUnwrap(host.catalogue)
        let cancelled = try await books.preview(values[0])
        await books.cancel()
        do { try await books.confirm(cancelled, localLossAndBackupAcknowledged: true); XCTFail() } catch {}
        let first = try await books.preview(values[0])
        try await books.confirm(first, localLossAndBackupAcknowledged: true)
        try await host.choose(values[0].id, from: books)
        let prior = try XCTUnwrap(host.model)
        await prior.refresh()
        prior.form = Booking(account: values[0].first.id, counterparty: "food", amount: "5", date: "2024-03-01")
        await prior.prepare()
        XCTAssertNotNil(prior.preview)
        host.backToBooks(books)
        XCTAssertTrue(prior.locked)
        XCTAssertNil(prior.preview)
        XCTAssertNil(prior.journal)
        try await host.choose(values[0].id, from: books)
        XCTAssertFalse(host.model === prior)
        host.backToBooks(books)
        let pending = try await books.preview(values[1])
        host.reconcile(grant(), active: false, unlocked: true)
        XCTAssertFalse(host.isOpen)
        do { try await books.confirm(pending, localLossAndBackupAcknowledged: true); XCTFail() } catch {}
        try await host.unlockLocalBooks(grant(), active: true, unlocked: true)
        let next = try XCTUnwrap(host.catalogue)
        let saved = try await next.list()
        XCTAssertEqual(saved, [values[0]])
        do { try await host.choose(values[0].id, from: books); XCTFail() } catch {}
        try await host.choose(values[0].id, from: next)
        host.reconcile(grant(writable: false), active: true, unlocked: true)
        XCTAssertFalse(host.isOpen)
        XCTAssertNil(host.catalogue)
    }

    func testLateUnlockCannotReplaceAnotherAccount() async throws {
        let (start, started) = AsyncStream<Void>.makeStream()
        let (finish, finished) = AsyncStream<Void>.makeStream()
        let host = FinanceWorkspaceHost { session in
            if session.scope.owner == "42" {
                started.yield()
                for await _ in finish { break }
            }
            return Self.isolated(session)
        }
        let first = Task { try await host.unlock(grant(), active: true, unlocked: true) }
        for await _ in start { break }
        host.revoke()
        try await host.unlock(grant(43), active: true, unlocked: true)
        let current = try XCTUnwrap(host.model)
        finished.yield()
        do { try await first.value; XCTFail() } catch FinanceError.locked {}
        XCTAssertTrue(host.model === current)
        host.revoke()
    }
}
#endif
