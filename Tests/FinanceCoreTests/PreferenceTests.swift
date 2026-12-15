#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class PreferenceTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        let grain: BookPreferences.Grain
        let rules: [BookPreferences.Rule]
        let examples: [[String?]]
        var value: BookPreferences { .init(grain: grain, rules: rules) }
    }

    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }

    private func sample() throws -> (Fixture, Journal) {
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json")))
        }
        let ledger = try JSONDecoder().decode(Ledger.self, from: data("ledger-v1"))
        let book = Journal(currency: ledger.currency, timezone: ledger.timezone, accounts: ledger.accounts, liquid: ["bank"])
        return (try JSONDecoder().decode(Fixture.self, from: data("preferences-v1")), book)
    }

    func testRawMerchantMatchingPriorityAndUserChoice() throws {
        let (f, book) = try sample()
        var value = f.value
        try value.validate(in: book)
        XCTAssertEqual(book.preferences.grain, .day)
        for example in f.examples {
            let form = Booking(account: try XCTUnwrap(example[1]), merchant: try XCTUnwrap(example[0]))
            XCTAssertEqual(value.suggestion(for: form, in: book), example[2])
        }
        var form = Booking(account: "bank", merchant: f.rules[0].merchant)
        value.rules[1].enabled = false
        XCTAssertEqual(value.suggestion(for: form, in: book), "food")
        form.account = "card"
        XCTAssertNil(value.suggestion(for: form, in: book))
        form.account = "bank"
        form.counterparty = "shopping"
        XCTAssertNil(value.suggestion(for: form, in: book))
        form.counterparty = ""
        form.kind = .refund
        XCTAssertNil(value.suggestion(for: form, in: book))
        value.rules[0].merchant = "é"
        form.kind = .expense
        form.merchant = "e\u{301}"
        XCTAssertNil(value.suggestion(for: form, in: book))
        form.merchant = "é"
        XCTAssertEqual(value.suggestion(for: form, in: book), "food")
    }

    func testStrictSchemaAndRuleLimits() throws {
        let (f, book) = try sample()
        var value = f.value
        for name in ["", "   ", "商户\n", "商户\u{7f}", String(repeating: "😀", count: 81)] {
            value.rules[0].merchant = name
            XCTAssertThrowsError(try value.validate(in: book))
        }
        value.rules[0].merchant = String(repeating: "😀", count: 80)
        try value.validate(in: book)
        value.rules[0].priority = 4
        XCTAssertThrowsError(try value.validate(in: book))
        value = f.value
        value.rules[0].id = f.rules[1].id
        XCTAssertThrowsError(try value.validate(in: book))
        value = f.value
        value.rules[1].funding = "food"
        XCTAssertThrowsError(try value.validate(in: book))
        var archived = book
        archived.archived.insert("food")
        XCTAssertThrowsError(try f.value.validate(in: archived))
        for raw in [#"{"action":"execute","snapshot":{"grain":"day","rules":[]}}"#,
                    #"{"action":"replace","snapshot":{"grain":"day","rules":[]},"memo":true}"#,
                    #"{"action":"replace","snapshot":{"grain":"day","rules":[],"extra":1}}"#,
                    #"{"action":"replace","snapshot":{"grain":"month","rules":[]}}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(PreferenceRevision.self, from: Data(raw.utf8)))
        }
    }

    func testConfirmationHistoryAndBackupReplay() async throws {
        let (f, book) = try sample()
        let clock = Clock(), key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let service = FinanceService(isolated: book, file: file, session: session, testKey: key, now: { clock.now() })
        let cancelled = try await service.preparePreferences(f.value, parent: nil, book: book.bookID)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let expired = try await service.preparePreferences(f.value, parent: nil, book: book.bookID)
        clock.expire()
        do { _ = try await service.confirmFromNativeView(expired); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let first = try await service.preparePreferences(f.value, parent: nil, book: book.bookID)
        XCTAssertEqual(first.before, first.after)
        let head = try await service.confirmFromNativeView(first)
        var revised = f.value
        revised.rules[1].enabled = false
        do { _ = try await service.preparePreferences(revised, parent: nil, book: book.bookID); XCTFail() } catch FinanceError.stale {}
        do { _ = try await service.preparePreferences(revised, parent: head, book: financeID()); XCTFail() } catch FinanceError.denied {}
        let second = try await service.preparePreferences(revised, parent: head, book: book.bookID)
        _ = try await service.confirmFromNativeView(second)
        let backup = try await service.beginLocalBackup()
        let archive = try await service.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let restored = try JSONDecoder().decode(AppleBackup.self, from: BackupContainer.open(archive, material: backup.material))
        _ = try restored.inspect(scope: scope)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let saved = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertEqual(saved.preferences, revised)
        XCTAssertEqual(saved.preferenceHistory.compactMap { $0.command.preferences?.snapshot }, [revised, f.value])
        XCTAssertEqual(restored.journal.preferenceHistory.map(\.time), saved.preferenceHistory.map(\.time))
        XCTAssertEqual(restored.journal.preferences, revised)
        XCTAssertEqual(saved.ledger, book.ledger)
        let next = try await service.preparePreferences(f.value, parent: saved.preferenceHistory.first?.id, book: book.bookID)
        session.revoke()
        do { _ = try await service.confirmFromNativeView(next); XCTFail() } catch FinanceError.locked {}
    }
}
#endif
