#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class BackupServiceTests: XCTestCase, @unchecked Sendable {
    func testCurrentClaimsAndStrictLegacyDocumentManifest() throws {
        let sample = try ClaimSample.load()
        var journal = try sample.journal(3)
        var claims = sample.plan(3)
        func save() throws {
            let revision = try journal.claimRevision(claims)
            _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                           changes: [], claims: revision), sync: false)
        }
        try save()
        claims[0].documents = ["d2"]
        try save()
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let current = try AppleBackup(scope: scope, journal: journal, sourceKey: nil)
        XCTAssertEqual(try current.inspect(scope: scope).missingDocuments, ["d2"])
        XCTAssertEqual(try current.inspect(scope: scope).historicalMissing, ["d1"])
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        func inspect() throws -> [String] {
            let copy = try JSONDecoder().decode(AppleBackup.self, from: JSONSerialization.data(withJSONObject: fields))
            return try copy.inspect(scope: scope).missingDocuments
        }
        fields["missingDocuments"] = ["d1", "d2"]
        XCTAssertThrowsError(try inspect())
        fields["documentIndexVersion"] = 99
        XCTAssertThrowsError(try inspect())
        fields.removeValue(forKey: "documentIndexVersion")
        XCTAssertEqual(try inspect(), ["d2"])
        for invalid in [["d2"], ["d1", "d1", "d2"], ["d1", "d2", "extra"]] {
            fields["missingDocuments"] = invalid
            XCTAssertThrowsError(try inspect())
        }
    }

    func testOneOriginalTwoIndependentPostingLinksAndRenewal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("ledger")
        let key = SymmetricKey(size: .bits256)
        let sample = try ClaimSample.load()
        let initial = try sample.journal(3)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        func open() throws -> FinanceService {
            let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            var state = initial
            if FileManager.default.fileExists(atPath: file.path) {
                let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
                let raw = try AES.GCM.open(box, using: key, authenticating: access.storageBinding)
                state = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
            }
            return FinanceService(isolated: state, file: file, session: access, testKey: key)
        }
        let first = try open()
        let bytes = Data("shared original".utf8)
        let doc = try await first.prepareOriginal(bytes)
        try await first.confirmOriginal(doc.id)
        let a = sample.transactions[0], b = sample.transactions[1]
        func change(_ service: FinanceService, _ tx: Posting, _ attach: Bool) async throws {
            let draft = try await service.prepareOriginalLink(doc.id, transaction: tx.id, attaching: attach)
            _ = try await service.confirmFromNativeView(draft)
        }
        try await change(first, a, true)
        try await change(first, b, true)
        let shared = try await first.beginLocalBackup()
        XCTAssertEqual(shared.preview.missingDocuments, [doc.id])
        await first.lock()
        let next = try open()
        let linked = try await next.snapshot()
        XCTAssertEqual(linked.originalLinks[doc.id]?.count, 2)
        do { try await change(next, a, true); XCTFail() } catch FinanceError.stale {}
        let revision = Revision(txID: a.id, parent: linked.heads[a.id], replacement: a)
        let edit = try await next.prepare(Mutation(requestID: financeID(), bookID: initial.bookID,
                                                   currency: .CNY, changes: [revision]))
        let head = try await next.confirmFromNativeView(edit)
        try await change(next, a, true)
        let renewed = try await next.snapshot()
        XCTAssertEqual(renewed.originalLinks[doc.id]?[a.id]?.head, head)
        XCTAssertEqual(renewed.originalLinks[doc.id]?[b.id], linked.originalLinks[doc.id]?[b.id])
        try await change(next, a, false)
        let partial = try await next.beginLocalBackup()
        XCTAssertEqual(partial.preview.missingDocuments, [doc.id])
        let remaining = try await next.snapshot()
        XCTAssertNil(remaining.originalLinks[doc.id]?[a.id])
        XCTAssertNotNil(remaining.originalLinks[doc.id]?[b.id])
        try await change(next, b, false)
        await next.lock()
        let last = try open()
        let final = try await last.beginLocalBackup()
        XCTAssertEqual(final.preview.missingDocuments, [])
        let state = try await last.snapshot()
        XCTAssertEqual(state.history.values.compactMap(\.command.originalLink).count, 5)
        XCTAssertEqual(try state.summary(), try initial.summary())
        let original = try await last.readOriginal(doc.id)
        XCTAssertEqual(original, bytes)
    }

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
        let isolated = try open("supplement")
        let base = try await isolated.prepareReadOnlyRestore(package.archive, material: draft.material)
        try await isolated.confirmReadOnlyRestore(id: base.id)
        let donor = try await isolated.prepareReadOnlyRestore(archive, material: draft.material)
        try await isolated.confirmReadOnlyRestore(id: donor.id)
        do {
            _ = try await isolated.prepareSupplement(target: base.id, material: draft.material,
                                                    donor: donor.id, donorMaterial: "wrong")
            XCTFail()
        } catch {}
        let repaired = try await isolated.prepareSupplement(target: base.id, material: draft.material,
                                                           donor: donor.id, donorMaterial: draft.material)
        XCTAssertEqual(repaired.preview.originalIDs, [document])
        XCTAssertEqual(repaired.preview.missingDocuments, ["d1", "d2"])
        try await isolated.confirmReadOnlyRestore(id: repaired.id)
        let filled = try await isolated.openReadOnlyCopy(id: repaired.id, material: draft.material)
        XCTAssertEqual(filled.statement, try journal.summary())
        XCTAssertEqual(filled.originalDigests[document], Data(SHA256.hash(data: try XCTUnwrap(originals[document]))))
        let untouched = try await isolated.openReadOnlyCopy(id: base.id, material: draft.material)
        let first = try await isolated.previewCopySwitch(id: base.id, material: draft.material)
        let current = try await isolated.confirmCopySwitch(first.id, material: draft.material)
        XCTAssertNil(current.previous)
        let second = try await isolated.previewCopySwitch(id: repaired.id, material: draft.material)
        let switched = try await isolated.confirmCopySwitch(second.id, material: draft.material)
        XCTAssertEqual(switched.previous, base.id)
        XCTAssertEqual(switched.view.originalDigests, filled.originalDigests)
        do { _ = try await isolated.confirmCopySwitch(second.id, material: draft.material); XCTFail() } catch {}
        let rollback = try await isolated.previewCopySwitch(id: base.id, material: draft.material, rollback: true)
        let reverted = try await isolated.confirmCopySwitch(rollback.id, material: draft.material)
        XCTAssertNil(reverted.previous)
        XCTAssertTrue(reverted.view.originalDigests.isEmpty)
        let cancelled = try await isolated.previewCopySwitch(id: donor.id, material: draft.material)
        await isolated.cancel()
        do { _ = try await isolated.confirmCopySwitch(cancelled.id, material: draft.material); XCTFail() } catch {}
        let liveAfterSwitch = try await isolated.snapshot()
        XCTAssertTrue(liveAfterSwitch.originalLinks.isEmpty)
        XCTAssertTrue(untouched.originalDigests.isEmpty)
        let destination = try open("destination", epoch: "2")
        let restore = try await destination.prepareReadOnlyRestore(archive, material: draft.material)
        XCTAssertTrue(restore.preview.olderEpoch)
        XCTAssertEqual(restore.preview.missingDocuments, ["d1", "d2"])
        let before = try await destination.readOnlyCopies()
        XCTAssertTrue(before.isEmpty)
        try await destination.confirmReadOnlyRestore(id: restore.id)
        await destination.lock()
        let reopened = try open("destination", epoch: "2")
        do { _ = try await reopened.previewCopySwitch(id: restore.id, material: draft.material); XCTFail() }
        catch FinanceError.denied {}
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
