#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class LocalBooksTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let key = SymmetricKey(size: .bits256)

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func fixture() throws -> [LocalBooks.Profile] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "local-books-v1", withExtension: "json"))
        return try JSONDecoder().decode([LocalBooks.Profile].self, from: Data(contentsOf: url))
    }

    private func access(_ owner: String = "42", epoch: String = "1", device: String = "d",
                        writable: Bool = true) throws -> FinanceSession {
        let scope = FinanceSession.Scope(owner: owner, device: device, session: financeID(), epoch: epoch, generation: 1)
        return try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: writable)
    }

    private func reject<T>(_ action: () async throws -> T, line: UInt = #line) async {
        do { _ = try await action(); XCTFail("unexpected success", line: line) } catch {}
    }

    func testIndependentBooksAndOldPreview() async throws {
        let profiles = try fixture(), host = try access()
        let books = try LocalBooks(session: host, root: root, credential: key)
        for value in profiles {
            let ticket = try await books.preview(value)
            try await books.confirm(ticket, localLossAndBackupAcknowledged: true)
            await reject { try await books.confirm(ticket, localLossAndBackupAcknowledged: true) }
            await reject { try await books.preview(value) }
            let folder = root.appendingPathComponent(value.id)
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                let bytes = try Data(contentsOf: file)
                for text in [value.name, value.first.alias] {
                    XCTAssertNil(bytes.range(of: Data(text.utf8)))
                    XCTAssertFalse(file.lastPathComponent.contains(text))
                }
            }
        }
        let first = try await books.select(profiles[0].id)
        let other = try LocalBooks(session: access(), root: root, credential: key)
        await reject { try await other.select(profiles[0].id) }
        let journal = try await first.snapshot()
        let form = Booking(account: profiles[0].first.id, counterparty: "food", amount: "38", date: "2024-03-01")
        let stale = try await first.prepare(form.command(in: journal))
        let second = try await books.select(profiles[1].id)
        let yen = try await second.snapshot()
        XCTAssertEqual(try yen.summary().balances[profiles[1].first.id], 5000)
        XCTAssertNil(try yen.summary().balances[profiles[0].first.id])
        let again = try await books.select(profiles[0].id)
        await reject { try await first.confirmFromNativeView(stale) }
        await reject { try await again.confirmFromNativeView(stale) }
        await reject { try await second.snapshot() }
        let command = try await again.prepare(form.command(in: journal))
        _ = try await again.confirmFromNativeView(command)
        await books.close()
        await reject { try await again.snapshot() }
        let reopened = try await other.list()
        XCTAssertEqual(reopened, profiles)
        for (i, profile) in profiles.enumerated() {
            let current = try await other.select(profile.id)
            let state = try await current.snapshot()
            XCTAssertEqual(state.ledger.currency, profile.currency)
            XCTAssertEqual(state.ledger.timezone, profile.zone)
            XCTAssertEqual(try state.summary().balances[profile.first.id], i == 0 ? 96200 : 5000)
        }
        await other.close()
    }

    func testCancelledExpiredRevokedAndInvalid() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var time = ContinuousClock.now
            func get() -> ContinuousClock.Instant { lock.withLock { time } }
            func advance() { lock.withLock { time = time.advanced(by: .seconds(300)) } }
        }
        let clock = Clock(), host = try access(), value = try fixture()[0]
        let books = try LocalBooks(session: host, root: root, credential: key, now: { clock.get() })
        for name in ["\u{3000}", "a\n", String(repeating: "x", count: 81)] {
            var invalid = value
            invalid.name = name
            await reject { try await books.preview(invalid) }
        }
        var invalid = value
        invalid.zone = "../"
        await reject { try await books.preview(invalid) }
        invalid = value
        invalid.first.balance = "001"
        await reject { try await books.preview(invalid) }
        let no = try await books.preview(value)
        await reject { try await books.confirm(no, localLossAndBackupAcknowledged: false) }
        await reject { try await books.confirm(no, localLossAndBackupAcknowledged: true) }
        let abandoned = try await books.preview(value)
        await books.cancel()
        await reject { try await books.confirm(abandoned, localLossAndBackupAcknowledged: true) }
        let expired = try await books.preview(value)
        clock.advance()
        await reject { try await books.confirm(expired, localLossAndBackupAcknowledged: true) }
        let revoked = try await books.preview(value)
        host.revoke()
        await reject { try await books.confirm(revoked, localLossAndBackupAcknowledged: true) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testScopeCredentialRaceAndFocusLoss() async throws {
        let host = try access(), value = try fixture()[0]
        let books = try LocalBooks(session: host, root: root, credential: key)
        let competing = try LocalBooks(session: access(), root: root, credential: key)
        let late = try await competing.preview(value)
        let ticket = try await books.preview(value)
        try await books.confirm(ticket, localLossAndBackupAcknowledged: true)
        await reject { try await competing.confirm(late, localLossAndBackupAcknowledged: true) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [value.id])
        for session in try [access("99"), access(epoch: "2"), access(device: "other")] {
            let wrong = try LocalBooks(session: session, root: root, credential: key)
            await reject { try await wrong.list() }
            await reject { try await wrong.select(value.id) }
        }
        let denied = try LocalBooks(session: access(writable: false), root: root, credential: key)
        await reject { try await denied.preview(value) }
        let wrong = try LocalBooks(session: access(), root: root, credential: SymmetricKey(size: .bits256))
        await reject { try await wrong.list() }
        await reject { try await wrong.select(value.id) }
        let active = try await books.select(value.id)
        host.revoke()
        await reject { try await active.snapshot() }
        await books.close()
    }
}
#endif
