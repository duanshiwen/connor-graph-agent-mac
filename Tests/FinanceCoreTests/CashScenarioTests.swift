#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class CashScenarioTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        struct Expected: Decodable {
            let base, alternative, delta: [String]
            let firstShortfall, alternativeFirstShortfall: Int?
        }
        let base, alternative: CashScenario
        let expected: Expected
    }
    private func load() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cash-scenarios-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testProjectionComparisonAndBoundaries() throws {
        let f = try load()
        let a = try f.base.project(), b = try f.alternative.project()
        XCTAssertEqual(a.balances.map(String.init), f.expected.base)
        XCTAssertEqual(b.balances.map(String.init), f.expected.alternative)
        XCTAssertEqual(a.firstShortfall, f.expected.firstShortfall)
        XCTAssertEqual(b.firstShortfall, f.expected.alternativeFirstShortfall)
        XCTAssertEqual(try f.base.difference(to: f.alternative).map(String.init), f.expected.delta)
        func value(_ opening: String, _ months: [[CashScenario.Item]] = [[]], _ verified: Bool = true,
                   name: String = "计划", currency: Currency = .CNY) -> CashScenario {
            CashScenario(id: f.base.id, name: name, currency: currency, opening: opening, verified: verified, months: months)
        }
        let i = f.base.months[0][0]
        XCTAssertThrowsError(try value("1", [[i], [i]]).project())
        XCTAssertThrowsError(try value("1", [], false).project())
        XCTAssertThrowsError(try value("1", [[]], false).project())
        XCTAssertThrowsError(try value("1", Array(repeating: [], count: 121)).project())
        XCTAssertThrowsError(try value("1", name: " \n").project())
        XCTAssertThrowsError(try value("1", name: String(repeating: "😀", count: 81)).project())
        for raw in ["01", "-0", "1.0", "+1", String(Int64.min)] {
            XCTAssertThrowsError(try value(raw).project())
        }
        XCTAssertThrowsError(try value(String(Int64.max), [[i, f.base.months[0][1]]]).project())
        XCTAssertThrowsError(try value("-1").difference(to: value(String(Int64.max))))
        XCTAssertThrowsError(try value("0").difference(to: f.base))
        XCTAssertThrowsError(try value("0").difference(to: value("0", currency: .USD)))
    }

    func testConfirmedRevisionsSurviveEncryptedReplay() async throws {
        let f = try load()
        let initial = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset], liquid: ["bank"])
        let old = try JSONEncoder().encode(initial)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("scenarioHeads"))
        _ = try JSONDecoder().decode(Journal.self, from: old).verifiedReplay()
        let scope = FinanceSession.Scope(owner: "42", device: "synthetic", session: "one", epoch: "1", generation: 1)
        let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let service = FinanceService(isolated: initial, file: file, session: access, testKey: key)
        let cancelled = try await service.prepareScenario(f.base, expectedHead: nil)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let draft = try await service.prepareScenario(f.base, expectedHead: nil)
        XCTAssertEqual(draft.before, draft.after)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let head = try await service.confirmFromNativeView(draft)
        let next = CashScenario(id: f.base.id, name: f.alternative.name, currency: .CNY, opening: f.alternative.opening,
                                verified: true, months: f.alternative.months)
        do { _ = try await service.prepareScenario(next, expectedHead: nil); XCTFail() } catch FinanceError.stale {}
        let revision = try await service.prepareScenario(next, expectedHead: head)
        let newHead = try await service.confirmFromNativeView(revision)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let bytes = try AES.GCM.open(box, using: key, authenticating: access.storageBinding)
        let journal = try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
        XCTAssertEqual(journal.scenarioHeads?[f.base.id], newHead)
        XCTAssertEqual(journal.scenarioHistory(f.base.id).compactMap { $0.command.scenario?.scenario }, [f.base, next])
        XCTAssertTrue(journal.pendingSeal.isEmpty)
        XCTAssertEqual(journal.ledger, initial.ledger)
        access.revoke()
        do { _ = try await service.prepareScenario(next, expectedHead: newHead); XCTFail() } catch FinanceError.locked {}
    }
}
#endif
