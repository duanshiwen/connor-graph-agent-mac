#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class LocalDraftTests: XCTestCase, @unchecked Sendable {
    private let key = SymmetricKey(size: .bits256)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["food": .expense, "bank": .asset], liquid: ["bank"])
    private var file: URL { root.appendingPathComponent("ledger") }
    private struct Vector: Decodable { let partial, updated: LocalDraft }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func fixture() throws -> Vector {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "local-draft-v1", withExtension: "json"))
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    private func open(owner: String = "42", device: String = "d", epoch: String = "1",
                      writable: Bool = true, credential: SymmetricKey? = nil) throws -> FinanceService {
        let scope = FinanceSession.Scope(owner: owner, device: device, session: financeID(), epoch: epoch, generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: writable)
        return FinanceService(isolated: journal, file: file, session: session, testKey: credential ?? key)
    }

    private func reject(_ service: FinanceService, _ action: LocalDraft.Action, line: UInt = #line) async {
        do { _ = try await service.localDraft(action, book: journal.bookID); XCTFail("unexpected success", line: line) }
        catch {}
    }

    func testResumeVersionDiscardAndBackupBoundary() async throws {
        let v = try fixture(), book = journal.bookID
        let first = try open()
        let empty = try await first.localDraft(.load, book: book)
        XCTAssertNil(empty)
        let initial = try await first.localDraft(.save(v.partial, expected: nil), book: book)
        let version = try XCTUnwrap(initial?.version)
        await first.lock()
        await reject(first, .load)
        let second = try open(), third = try open()
        let resumed = try await second.localDraft(.load, book: book)
        XCTAssertEqual(resumed?.form, v.partial)
        let old = try await third.localDraft(.load, book: book)
        XCTAssertEqual(old, resumed)
        let updated = try await second.localDraft(.save(v.updated, expected: version), book: book)
        let current = try XCTUnwrap(updated?.version)
        XCTAssertNotEqual(current, version)
        await reject(third, .save(v.partial, expected: version))
        await reject(third, .save(v.partial, expected: nil))
        await reject(third, .discard(expected: version))
        await second.cancel()
        let readonly = try open(writable: false)
        let loaded = try await readonly.localDraft(.load, book: book)
        XCTAssertEqual(loaded?.form, v.updated)
        await reject(readonly, .save(v.partial, expected: current))
        await reject(readonly, .discard(expected: current))
        for other in try [open(owner: "43"), open(epoch: "2"), open(device: "d2")] {
            let missing = try await other.localDraft(.load, book: book)
            XCTAssertNil(missing)
        }
        let state = try await second.snapshot()
        XCTAssertTrue(state.history.isEmpty && state.pendingSeal.isEmpty)
        let backup = try AppleBackup(scope: second.session.scope, journal: state, sourceKey: nil)
        let bytes = try JSONEncoder().encode(backup)
        let folder = try LocalDraft.Store(ledger: file, scope: second.session.scope, book: book, key: key).folder
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let sealed = try Data(contentsOf: folder.appendingPathComponent("form.sealed"))
        for text in [current, v.updated.day, v.updated.lines] {
            XCTAssertNil(bytes.range(of: Data(text.utf8)))
            XCTAssertNil(sealed.range(of: Data(text.utf8)))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        _ = try await second.localDraft(.discard(expected: current), book: book)
        let discarded = try await third.localDraft(.load, book: book)
        XCTAssertNil(discarded)
    }

    @MainActor
    func testContinueCancelRepreviewConfirmDiscard() async throws {
        let v = try fixture(), service = try open()
        let model = FinanceViewModel(service: service)
        await model.refresh()
        model.form = try v.partial.booking()
        XCTAssertEqual(model.form.amount, "38.")
        model.form.note = "not part of the draft"
        model.form.merchant = "not saved"
        await model.saveDraft()
        model.form = Booking()
        await model.loadDraft()
        XCTAssertEqual(model.draftText, v.partial)
        model.draftText = v.updated
        model.draftText = nil
        await model.loadDraft()
        XCTAssertEqual(model.draftText, v.partial)
        model.draftText = v.updated
        await model.saveDraft()
        model.fillDraft()
        XCTAssertEqual(model.form.merchant, "")
        XCTAssertEqual(model.form.note, "")
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.journal?.history.count, 0)
        await model.prepare()
        XCTAssertEqual(model.preview?.after.expense, 3800)
        await model.confirm()
        XCTAssertEqual(model.journal?.history.count, 1)
        XCTAssertEqual(model.statement?.expense, 3800)
        await model.loadDraft()
        XCTAssertEqual(model.draftText, v.updated)
        let version = try XCTUnwrap(model.localDraftVersion)
        await model.discardDraft(version)
        XCTAssertNil(model.localDraftVersion)
        XCTAssertEqual(model.journal?.history.count, 1)
        var split = v.updated
        split.lines = "food 38.00, shopping 20.00"
        XCTAssertEqual(try LocalDraft.capture(split.booking()), split)
        split.lines = ""
        XCTAssertEqual(try split.booking().amount, "")
        model.lock()
        XCTAssertNil(model.draftText)
    }

    func testTamperWrongKeyAndBounds() async throws {
        let v = try fixture(), service = try open(), book = journal.bookID
        let saved = try await service.localDraft(.save(v.partial, expected: nil), book: book)
        let version = try XCTUnwrap(saved?.version)
        var draft = LocalDraft(kind: "", day: "", funding: "", lines: "\u{3000}", original: "")
        XCTAssertThrowsError(try draft.validate())
        draft.lines = String(repeating: "🌿", count: 4096)
        try draft.validate()
        draft.lines += "1"
        await reject(service, .save(draft, expected: version))
        for bad in ["a\n", "\u{7f}", "\u{0}"] {
            draft.lines = bad
            await reject(service, .save(draft, expected: version))
        }
        let wrong = try open(credential: SymmetricKey(size: .bits256))
        await reject(wrong, .load)
        await reject(wrong, .save(v.updated, expected: nil))
        await reject(wrong, .discard(expected: version))
        let folder = try LocalDraft.Store(ledger: file, scope: service.session.scope, book: book, key: key).folder
        let path = folder.appendingPathComponent("form.sealed")
        var bytes = try Data(contentsOf: path)
        bytes[12] ^= 1
        try bytes.write(to: path)
        await reject(service, .load)
        await reject(service, .save(v.updated, expected: nil))
        await reject(service, .discard(expected: version))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }
}
#endif
