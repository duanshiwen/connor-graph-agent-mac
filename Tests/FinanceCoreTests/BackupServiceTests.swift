#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class BackupServiceTests: XCTestCase, @unchecked Sendable {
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
