#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class WatchSnapshotTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        struct Expected: Decodable { let old, current: String; let withoutConfirmation: String? }
        let first, revised: WatchSnapshot
        let through: String
        let expected: Expected
    }

    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }

    private func load() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "watch-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testQuoteRules() throws {
        let f = try load()
        XCTAssertEqual(try f.first.quote(through: f.through)?.price_minor, f.expected.withoutConfirmation)
        XCTAssertEqual(try f.first.quote(through: f.through, confirmedPrior: true)?.price_minor, f.expected.old)
        XCTAssertEqual(try f.revised.quote(through: f.through, confirmedPrior: true)?.price_minor, f.expected.current)
        XCTAssertEqual(try f.first.quote(through: "2024-02-29")?.price_minor, f.expected.old)
        XCTAssertNil(try f.first.quote(through: "2024-02-27", confirmedPrior: true))
        XCTAssertThrowsError(try f.first.quote(through: "2023-02-29"))
        func validate(_ quotes: [WatchSnapshot.Quote], market: String = "TEST", note: String = "") throws {
            try WatchSnapshot(id: f.first.id, instrument: f.first.instrument, market: market, currency: .USD,
                              watch: true, note: note, quotes: quotes).validate()
        }
        try validate([], note: String(repeating: "😀", count: 2000))
        XCTAssertThrowsError(try validate([], note: "private\ntext"))
        XCTAssertThrowsError(try validate([], note: String(repeating: "😀", count: 2001)))
        XCTAssertThrowsError(try validate([], market: "TeST"))
        XCTAssertThrowsError(try validate(f.first.quotes.reversed()))
        XCTAssertThrowsError(try validate([f.first.quotes[0], f.first.quotes[0]]))
        XCTAssertThrowsError(try validate([.init(date: f.through, price_minor: "5", source: "  ")]))
        for invalid in ["00", "0", "-1", "3.14", "9223372036854775808"] {
            XCTAssertThrowsError(try validate([.init(date: f.through, price_minor: invalid, source: "synthetic")]))
        }
    }

    func testConfirmedQuoteVersionsAndExplicitHolding() async throws {
        let f = try load()
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset], liquid: ["bank"])
        let clock = Clock(), key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let service = FinanceService(isolated: journal, file: file, session: session, testKey: key, now: { clock.now() })
        let cancelled = try await service.prepareWatch(f.first, expectedHead: nil)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let expired = try await service.prepareWatch(f.first, expectedHead: nil)
        clock.expire()
        do { _ = try await service.confirmFromNativeView(expired); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let first = try await service.prepareWatch(f.first, expectedHead: nil)
        XCTAssertEqual(first.before, first.after)
        let original = try await service.confirmFromNativeView(first)
        do { _ = try await service.prepareWatch(f.revised, expectedHead: nil); XCTFail() } catch FinanceError.stale {}
        let second = try await service.prepareWatch(f.revised, expectedHead: original)
        let current = try await service.confirmFromNativeView(second)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let saved = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertEqual(saved.ledger, journal.ledger)
        XCTAssertTrue(saved.pendingSeal.isEmpty)
        XCTAssertEqual(saved.watchHistory(f.first.id).compactMap { $0.command.observation?.snapshot }, [f.first, f.revised])
        XCTAssertEqual(saved.currentWatch(f.first.id)?.id, current)
        let holding = Holding(key: .init(account: "bank", instrument: f.first.instrument, currency: .CNY), unitScale: 0,
                              events: [.init(id: financeID(), date: "2024-01-01", kind: .buy, units: "1", gross: "800", fee: "0")],
                              price: nil)
        XCTAssertNil(try holding.project(through: f.through).market)
        func market(_ version: String, _ prior: Bool) throws -> Int64? {
            try saved.value(holding, market: f.first.market, watchID: f.first.id, version: version,
                            through: f.through, confirmedPrior: prior).market
        }
        XCTAssertNil(try market(current, false))
        XCTAssertEqual(try market(original, true), Int64(f.expected.old))
        XCTAssertEqual(try market(current, true), Int64(f.expected.current))
        XCTAssertThrowsError(try market(financeID(), true))
        for (id, currency, parent) in [(financeID(), Currency.CNY, nil as String?), (f.first.id, .USD, current)] {
            let invalid = WatchSnapshot(id: id, instrument: f.first.instrument, market: f.first.market, currency: currency,
                                        watch: true, note: "", quotes: [])
            do { _ = try await service.prepareWatch(invalid, expectedHead: parent); XCTFail() } catch {}
        }
        session.revoke()
        do { _ = try await service.prepareWatch(f.first, expectedHead: current); XCTFail() } catch FinanceError.locked {}
    }
}
#endif
