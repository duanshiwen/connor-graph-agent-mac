#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class ReadOnlyRestoreTests: XCTestCase, @unchecked Sendable {
    func testConfirmationAndSeparateReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("live")
        let sentinel = Data("untouched".utf8)
        try sentinel.write(to: file)
        let journal = try ClaimSample.load().journal(3)
        func open(_ owner: String = "42", _ epoch: String = "2") throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: owner, device: "local", session: financeID(), epoch: epoch, generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: journal, file: file, session: session)
        }
        let source = try open("42", "1")
        let export = try await source.beginLocalBackup()
        let material = export.material
        let bytes = try await source.confirmLocalBackup(id: export.id, reentered: material)
        let current = try open()
        let cancelled = try await current.prepareReadOnlyRestore(bytes, material: material)
        await current.cancel()
        do { try await current.confirmReadOnlyRestore(id: cancelled.id); XCTFail() } catch FinanceError.stale {}
        let noSpace = try await current.prepareReadOnlyRestore(bytes, material: material)
        await current.limitRestoreSpace(0)
        do { try await current.confirmReadOnlyRestore(id: noSpace.id); XCTFail() }
        catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteOutOfSpace) }
        let expired = try await current.prepareReadOnlyRestore(bytes, material: material)
        current.session.revoke()
        do { try await current.confirmReadOnlyRestore(id: expired.id); XCTFail() } catch FinanceError.locked {}
        let destination = try open()
        let empty = try await destination.readOnlyCopies()
        XCTAssertTrue(empty.isEmpty)
        let draft = try await destination.prepareReadOnlyRestore(bytes, material: material)
        XCTAssertTrue(draft.preview.olderEpoch)
        try await destination.confirmReadOnlyRestore(id: draft.id)
        do { try await destination.confirmReadOnlyRestore(id: draft.id); XCTFail() } catch FinanceError.stale {}
        let reopened = try open()
        let ids = try await reopened.readOnlyCopies()
        XCTAssertEqual(ids, [draft.id])
        let result = try await reopened.openReadOnlyCopy(id: draft.id, material: material)
        XCTAssertEqual(result.statement, try journal.summary())
        XCTAssertTrue(result.summary.olderEpoch)
        for bad in [try open("43"), try open("42","3")] {
            do { _ = try await bad.openReadOnlyCopy(id: draft.id, material: material); XCTFail() } catch {}
        }
        do { _ = try await reopened.openReadOnlyCopy(id: draft.id, material: BackupContainer.newRecoveryMaterial()); XCTFail() } catch {}
        do { _ = try await reopened.openReadOnlyCopy(id: "../live", material: material); XCTFail() } catch {}
        let saved = file.appendingPathExtension("readonly").appendingPathComponent(draft.id)
        var encrypted = try Data(contentsOf: saved)
        XCTAssertNotEqual(encrypted, bytes)
        XCTAssertNil(encrypted.range(of: Data(journal.bookID.utf8)))
        encrypted[20] ^= 1
        try encrypted.write(to: saved)
        do { _ = try await reopened.openReadOnlyCopy(id: draft.id, material: material); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: file), sentinel)
    }
}
#endif
