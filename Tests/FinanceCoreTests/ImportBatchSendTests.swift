#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class ImportBatchSendTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private var file: URL { root.appendingPathComponent("ledger") }
    private let device = financeID()
    private let signer = Curve25519.Signing.PrivateKey()
    private let master = SymmetricKey(size: .bits256), source = SymmetricKey(size: .bits256)
    private let keys = ["1": SymmetricKey(size: .bits256), "2": SymmetricKey(size: .bits256)]
    private let seed = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                               accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
    private let mapping = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: ["绑定卡": "bank"])

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func service(epoch: String = "1", reopen: Bool = false) throws -> FinanceService {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scope = FinanceSession.Scope(owner: "42", device: device, session: financeID(), epoch: epoch, generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let local: Journal
        if reopen {
            let data = try Data(contentsOf: file)
            let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: master, authenticating: session.storageBinding)
            local = try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
        } else { local = seed }
        return FinanceService(isolated: local, file: file, session: session, sourceKey: source, testKey: master)
    }

    private func grant(_ service: FinanceService, version: Int64 = 1, enabled: Bool = true) -> ImportSendAccess {
        ImportSendAccess(session: service.session, book: seed.bookID, signingKey: signer.publicKey.rawRepresentation,
                         enabled: enabled, version: version, keys: keys)
    }

    private func rows(_ count: Int) throws -> Data {
        struct Sample: Decodable { let header, template: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "import-resume-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        var text = sample.header + "\n"
        for i in 1...count { text += sample.template.replacingOccurrences(of: "{n}", with: String(i)) + "\n" }
        return Data(text.utf8)
    }

    private func confirm(_ local: FinanceService, _ access: ImportSendAccess, count: Int) async throws -> String {
        let selection = try await local.syntheticWallet(rows(count))
        let review = try await local.reviewWalletForSending(id: selection.id, mapping: mapping, access: access)
        let preview = try XCTUnwrap(review.approval)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        return try await local.confirmFromNativeView(preview)
    }

    func testPersistedSenderIdentityAndReceiverCompatibility() async throws {
        let local = try service(), access = grant(local)
        let operation = try await confirm(local, access, count: 501)
        var queue = try await local.stagedUpload(operation, access: access)
        XCTAssertEqual(queue.records.count, 2)
        XCTAssertTrue(queue.cursors.isEmpty)
        let active = try await local.snapshot()
        let imported = try XCTUnwrap(active.history[queue.command])
        XCTAssertEqual(imported.id, operation)
        XCTAssertEqual(imported.command.walletImport?.sendBinding?.batch, queue.binding.batch)
        XCTAssertThrowsError(try queue.addManifest(scope: local.session.scope, journal: active, access: access))
        try queue.acknowledge(1)
        XCTAssertThrowsError(try queue.addManifest(scope: local.session.scope, journal: active, access: access))
        try queue.acknowledge(2)
        try queue.addManifest(scope: local.session.scope, journal: active, access: access)
        var receiver = try ImportBatchProjection(seed: seed)
        for (index, record) in queue.records.enumerated() {
            let data = try record.open(owner: "42", epoch: "1", key: XCTUnwrap(keys["1"]))
            let event = try ImportBatchEvent(data)
            XCTAssertEqual(event.header.operation, operation)
            XCTAssertEqual(event.header.command, queue.command)
            XCTAssertEqual(event.header.batch, queue.binding.batch)
            switch event.payload {
            case .part(let i, let part):
                XCTAssertEqual(i, index)
                XCTAssertEqual(part.rows.count, index == 0 ? 500 : 1)
            case .commit(_, let ids):
                XCTAssertEqual(index, 2)
                XCTAssertEqual(ids, queue.records.prefix(2).map(\.recordId))
            default: XCTFail()
            }
            _ = try receiver.consume(event, recordID: record.recordId)
        }
        XCTAssertEqual(try receiver.journal.summary(), try active.summary())
        XCTAssertEqual(receiver.journal.ledger.transactions, active.ledger.transactions)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let ciphertext = try Data(contentsOf: url)
            for field in ["import.part", "wallet01", queue.binding.batch, operation, queue.records[0].recordId] {
                XCTAssertNil(ciphertext.range(of: Data(field.utf8)))
            }
        }
        await local.lock()
        let reopened = try service(reopen: true)
        do { _ = try await reopened.stagedUpload(operation, access: access); XCTFail() } catch {}
        let next = try await reopened.stagedUpload(operation, access: grant(reopened))
        XCTAssertEqual(Array(queue.records.prefix(2)), next.records)
        let wrong = try service(epoch: "2")
        do { _ = try await wrong.stagedUpload(operation, access: grant(wrong)); XCTFail() } catch {}
        let (_, review) = try await reopened.reviewWithdrawal(operation, revision: 1)
        _ = try await reopened.confirmFromNativeView(XCTUnwrap(review))
        do { _ = try await reopened.stagedUpload(operation, access: grant(reopened)); XCTFail() } catch {}
    }

    func testDisabledRevokedAndLocalOnlyCannotEnroll() async throws {
        let local = try service()
        let picked = try await local.syntheticWallet(rows(2))
        do { _ = try await local.reviewWalletForSending(id: picked.id, mapping: mapping, access: grant(local, enabled: false)); XCTFail() } catch {}
        let access = grant(local)
        let tentative = try await local.reviewWalletForSending(id: picked.id, mapping: mapping, access: access)
        let preview = try XCTUnwrap(tentative.approval)
        access.revoke()
        do { _ = try await local.confirmFromNativeView(preview); XCTFail() } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        do { _ = try await local.prepare(preview.command); XCTFail() } catch {}
        let again = try await local.syntheticWallet(rows(2))
        let review = try await local.reviewWallet(id: again.id, mapping: mapping)
        let op = try await local.confirmFromNativeView(XCTUnwrap(review.approval))
        do { _ = try await local.stagedUpload(op, access: grant(local)); XCTFail() } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["ledger"])
    }
}
#endif
