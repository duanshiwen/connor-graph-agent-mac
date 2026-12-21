#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ImportBatchConfirmationTests: XCTestCase, @unchecked Sendable {
    private typealias Vector = ImportBatchTests.Vector
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let key = SymmetricKey(size: .bits256), source = SymmetricKey(size: .bits256)
    private let device = financeID()

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func seeded(_ v: Vector, source: String? = nil, command: String = financeID(),
                        operation: String = financeID(), transaction: String = financeID()) throws -> Journal {
        var ledger = v.seed
        let posting = try Posting(id: transaction, business_date: "2024-02-15",
                                  entries: [Entry("food", 500), Entry("bank", -500)], strong_key: source)
        let change = Revision(txID: transaction, parent: nil, replacement: posting)
        let mutation = Mutation(requestID: command, bookID: ledger.bookID, currency: .CNY, changes: [change])
        _ = try ledger.apply(mutation, sync: false, operationID: operation)
        return ledger
    }

    private func open(_ journal: Journal, file: URL) throws -> FinanceService {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scope = FinanceSession.Scope(owner: "42", device: device, session: financeID(), epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        return FinanceService(isolated: journal, file: file, session: session, sourceKey: source, testKey: key)
    }

    private func stage(_ v: Vector, service: FinanceService) async throws {
        let scope = service.session.scope
        func seal(_ obj: [String: Any]) throws -> FinanceRecord {
            try FinanceRecord.seal(JSONSerialization.data(withJSONObject: obj),
                owner: scope.owner, epoch: scope.epoch, version: "1", key: key)
        }
        let a = try seal(v.a), b = try seal(v.b)
        var manifest = v.manifest
        manifest["record_ids"] = [a.recordId, b.recordId]
        let rows = [b, try seal(manifest), a].enumerated().map { i, record in
            return FinanceInbox.Delivery(cursor: String(i + 1), deviceId: device,
                                         recordId: record.recordId, envelope: record.envelope)
        }
        let page = FinanceInbox.Page(records: rows, nextCursor: "3", highWater: "3", hasMore: false)
        try await service.receivePage(scope: scope, after: "0", data: JSONEncoder().encode(page))
        for position: Int64 in [1, 2, 3] {
            _ = try await service.stageImportRecord(scope: scope, cursor: position, keys: ["1": key])
        }
    }

    private func preview(_ v: Vector, on service: FinanceService) async throws -> FinanceService.Preview {
        let review = try await service.reviewImportBatch(v.id, scope: service.session.scope)
        return try XCTUnwrap(review.approval)
    }

    private func reopen(_ file: URL, _ service: FinanceService) async throws -> FinanceService {
        let binding = service.session.storageBinding
        await service.lock()
        let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file)), using: key, authenticating: binding)
        let recovered = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        return try open(recovered, file: file)
    }

    func testRevalidationSingleReceiptAndWithdrawalAfterReopen() async throws {
        let v = try Vector(), seed = try seeded(v)
        let file = root.appendingPathComponent("local")
        let service = try open(seed, file: file)
        try await stage(v, service: service)
        let stale = try await preview(v, on: service)
        let old = try await preview(v, on: service)
        do { _ = try await service.confirmFromNativeView(stale); XCTFail() } catch FinanceError.stale {}
        let inbox = file.appendingPathExtension("inbox")
        try Data(contentsOf: inbox).write(to: inbox, options: .atomic)
        do { _ = try await service.confirmFromNativeView(old); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await preview(v, on: service)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let approval = try await preview(v, on: service)
        XCTAssertEqual(approval.before.expense, 500)
        XCTAssertEqual(approval.after.expense, 7100)
        let active = try await service.snapshot()
        XCTAssertEqual(active.history.count, 1)
        let receipt = try await service.confirmFromNativeView(approval)
        XCTAssertEqual(receipt, v.manifest["op_id"] as? String)
        let original = try Data(contentsOf: file)
        let retry = try await service.confirmFromNativeView(approval)
        XCTAssertEqual(retry, receipt)
        let resumed = try await reopen(file, service)
        let previous = try await resumed.reviewImportBatch(v.id, scope: resumed.session.scope)
        XCTAssertNil(previous.approval)
        XCTAssertEqual(previous.previous, receipt)
        XCTAssertEqual(original, try Data(contentsOf: file))
        let (review, removal) = try await resumed.reviewWithdrawal(receipt, revision: 2)
        XCTAssertTrue(review.review.isEmpty)
        let undo = try XCTUnwrap(removal)
        XCTAssertEqual(undo.command.changes.count, 3)
        XCTAssertEqual(undo.after.expense, 500)
        _ = try await resumed.confirmFromNativeView(undo)
        let reopened = try await reopen(file, resumed)
        let final = try await reopened.snapshot()
        XCTAssertEqual(final.history.count, 3)
        XCTAssertEqual(final.ledger.transactions, seed.ledger.transactions)
        XCTAssertEqual(try final.summary(), try seed.summary())
        let replay = try await reopened.reviewImportBatch(v.id, scope: reopened.session.scope)
        XCTAssertNil(replay.approval)
        XCTAssertEqual(replay.previous, receipt)
        XCTAssertTrue(final.pendingSeal.isEmpty)
    }

    func testIdentitySourceCollisionsAndRevocationPreserveBothFiles() async throws {
        let v = try Vector(), row = try XCTUnwrap((v.a["rows"] as? [[String]])?.first)
        let op = try XCTUnwrap(v.manifest["op_id"] as? String)
        let command = try XCTUnwrap(v.manifest["command_id"] as? String)
        for seed in try [seeded(v, command: command), seeded(v, operation: op),
                         seeded(v, transaction: row[0]), seeded(v, source: row[2]), seeded(v)] {
            let file = root.appendingPathComponent(financeID())
            let service = try open(seed, file: file)
            try await stage(v, service: service)
            let inbox = file.appendingPathExtension("inbox")
            let bytes = try Data(contentsOf: inbox)
            if seed.history[command] != nil || seed.history.values.first?.id == op ||
                seed.heads[row[0]] != nil || seed.ledger.transactions.first?.strong_key != nil {
                do { _ = try await service.reviewImportBatch(v.id, scope: service.session.scope); XCTFail() }
                catch FinanceError.duplicate {}
            } else {
                let draft = try await preview(v, on: service)
                service.session.revoke()
                do { _ = try await service.confirmFromNativeView(draft); XCTFail() } catch FinanceError.locked {}
            }
            XCTAssertEqual(try Data(contentsOf: inbox), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }
}
#endif
