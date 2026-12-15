#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class BackupServiceTests: XCTestCase, @unchecked Sendable {
    func testSharedPackageEncodingAndDamage() throws {
        struct Fixture: Decodable {
            struct Item: Decodable { let id: String; let plaintext: Data }
            let key: String
            let archive, journal, payload: Data
            let originals: [Item]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "package-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let ids = f.originals.map(\.id)
        let contents = Dictionary(uniqueKeysWithValues: f.originals.map { ($0.id, $0.plaintext) })
        let payload = try BackupContainer.open(f.archive, material: f.key)
        XCTAssertEqual(payload, f.payload)
        let package = try OriginalBundle.decode(payload)
        XCTAssertEqual(package.archive, f.journal)
        XCTAssertEqual(package.documents, contents)
        XCTAssertEqual(try OriginalBundle.encode(archive: f.journal, ids: ids) { try XCTUnwrap(contents[$0]) }, payload)
        let zero = try OriginalBundle.encode(archive: f.journal, ids: []) { _ in Data() }
        XCTAssertTrue(try OriginalBundle.decode(zero).documents.isEmpty)
        for n in payload.indices { XCTAssertThrowsError(try OriginalBundle.decode(payload.prefix(n))) }
        XCTAssertThrowsError(try OriginalBundle.decode(payload + Data([0])))
        var changed = payload
        changed[changed.count - 1] ^= 1
        XCTAssertThrowsError(try OriginalBundle.decode(changed))
        let first = 16 + f.journal.count
        let second = first + 72 + f.originals[0].plaintext.count
        changed = payload
        changed.replaceSubrange(second..<(second + 36), with: payload[first..<(first + 36)])
        XCTAssertThrowsError(try OriginalBundle.decode(changed))
        changed = payload
        changed[first - 4] = 1
        XCTAssertThrowsError(try OriginalBundle.decode(changed))
        for invalid in [Array(ids.reversed()), [ids[0], ids[0]], [ids[0].uppercased()], ["invalid"]] {
            XCTAssertThrowsError(try OriginalBundle.encode(archive: f.journal, ids: invalid) { _ in Data([1]) })
        }
        XCTAssertThrowsError(try OriginalBundle.encode(archive: f.journal, ids: ids) { _ in Data() })
        XCTAssertThrowsError(try OriginalBundle.encode(archive: f.journal, ids: ids) { _ in Data(count: 16 << 20) })
    }

    func testJointBackupPreservesDocumentsWithoutActivation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ClaimSample.load()
        var journal = try fixture.journal(3)
        let plan = try journal.claimRevision(fixture.plan(3))
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                       changes: [], claims: plan), sync: false)
        func open(_ path: String, owner: String = "42", epoch: String = "1", different: Bool = false) throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: owner, device: "local", session: financeID(), epoch: epoch, generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            let book = try different ? fixture.journal(3) : journal
            let file = root.appendingPathComponent(path).appendingPathComponent("ledger")
            return FinanceService(isolated: book, file: file, session: session)
        }
        let source = try open("source")
        var originals = [String: Data]()
        for data in [Data("synthetic".utf8), Data([0, 255, 3])] {
            let preview = try await source.prepareOriginal(data)
            try await source.confirmOriginal(preview.id)
            originals[preview.id] = data
        }
        let document = try XCTUnwrap(originals.keys.first)
        let tx = try XCTUnwrap(journal.ledger.transactions.first)
        let link = try await source.prepareOriginalLink(document, transaction: tx.id, attaching: true)
        _ = try await source.confirmFromNativeView(link)
        let draft = try await source.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(draft.preview.originalIDs, originals.keys.sorted())
        XCTAssertEqual(draft.preview.missingDocuments, ["d1", "d2"])
        let archive = try await source.confirmLocalBackup(id: draft.id, reentered: draft.material)
        let package = try OriginalBundle.decode(BackupContainer.open(archive, material: draft.material))
        XCTAssertEqual(package.documents, originals)
        XCTAssertNotEqual(archive[8..<20], package.archive[8..<20])
        for wrong in [try open("other", owner: "43"), try open("different", different: true)] {
            do { _ = try await wrong.prepareReadOnlyRestore(archive, material: draft.material); XCTFail() }
            catch FinanceError.denied {}
        }
        let destination = try open("destination", epoch: "2")
        let restore = try await destination.prepareReadOnlyRestore(archive, material: draft.material)
        XCTAssertTrue(restore.preview.olderEpoch)
        XCTAssertEqual(restore.preview.missingDocuments, ["d1", "d2"])
        let before = try await destination.readOnlyCopies()
        XCTAssertTrue(before.isEmpty)
        try await destination.confirmReadOnlyRestore(id: restore.id)
        await destination.lock()
        let reopened = try open("destination", epoch: "2")
        let copy = try await reopened.openReadOnlyCopy(id: restore.id, material: draft.material)
        XCTAssertEqual(copy.statement, try journal.summary())
        XCTAssertEqual(copy.originalDigests, originals.mapValues { Data(SHA256.hash(data: $0)) })
        let live = try await reopened.originalIDs()
        XCTAssertTrue(live.isEmpty)
        let state = try await reopened.snapshot()
        XCTAssertTrue(state.originalLinks.isEmpty)
    }

    func testIsolatedRestore() async throws {
        let fixture = try ClaimSample.load()
        var j = try fixture.journal(3)
        let plan = try j.claimRevision(fixture.plan(3))
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY, changes: [], claims: plan), sync: false)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: url) }
        let sentinel = Data("untouched".utf8)
        try sentinel.write(to: url)
        func open(_ user: String = "42", _ epoch: String = "1") throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: user, device: "PRIVATE_DEVICE", session: "PRIVATE_SESSION",
                                             epoch: epoch, generation: 1)
            let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: j, file: url, session: access)
        }
        let source = try open()
        let cancelled = try await source.beginLocalBackup()
        await source.cancel()
        do { _ = try await source.confirmLocalBackup(id: cancelled.id, reentered: cancelled.material); XCTFail() }
        catch FinanceError.stale {}
        let draft = try await source.beginLocalBackup()
        do { _ = try await source.confirmLocalBackup(id: draft.id, reentered: cancelled.material); XCTFail() }
        catch FinanceError.stale {}
        let archive = try await source.confirmLocalBackup(id: draft.id, reentered: draft.material)
        let payload = try BackupContainer.open(archive, material: draft.material)
        let text = String(decoding: payload, as: UTF8.self)
        for forbidden in ["PRIVATE_DEVICE","PRIVATE_SESSION", draft.material, draft.id, "summaryGrant", "approval"] {
            XCTAssertFalse(text.contains(forbidden))
        }
        XCTAssertTrue(text.contains("partial"))
        let next = try open("42","2")
        let review = try await next.previewLocalBackup(archive, material: draft.material)
        XCTAssertTrue(review.olderEpoch)
        XCTAssertTrue(review.missingSourceKey)
        XCTAssertEqual(review.missingDocuments, ["d1","d2"])
        XCTAssertEqual(review.postingCount, 5)
        do { _ = try await open("43").previewLocalBackup(archive, material: draft.material); XCTFail() }
        catch FinanceError.denied {}
        do { _ = try await next.previewLocalBackup(archive, material: cancelled.material); XCTFail() } catch {}
        var damaged = archive
        damaged[20] ^= 1
        do { _ = try await next.previewLocalBackup(damaged, material: draft.material); XCTFail() } catch {}
        let stale = try await next.beginLocalBackup()
        next.session.revoke()
        do { _ = try await next.confirmLocalBackup(id: stale.id, reentered: stale.material); XCTFail() }
        catch FinanceError.locked {}
        XCTAssertEqual(try Data(contentsOf: url), sentinel)
    }
}
#endif
