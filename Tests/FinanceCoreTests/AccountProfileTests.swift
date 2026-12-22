#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class AccountProfileTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable { let asset, card, unknown: AccountProfile }
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let key = SymmetricKey(size: .bits256)
    private let empty = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["opening": .equity, "food": .expense], liquid: [])

    private func fixture() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "account-profile-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func open(_ journal: Journal) throws -> FinanceService {
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: financeID(), epoch: "1", generation: 1)
        let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        return FinanceService(isolated: journal, file: file, session: access, testKey: key)
    }

    private func preview(_ service: FinanceService, _ profile: AccountProfile, archive: Bool = false) async throws -> FinanceService.Preview {
        let journal = try await service.snapshot()
        let revision = AccountRevision(profile: profile, archived: archive,
                                       parent: journal.accountRequests?[profile.id], revision: journal.history.count)
        return try await service.prepareAccount(revision, book: journal.bookID)
    }

    func testCardStatementAndDueDaysAreIndependent() throws {
        var journal=empty
        var card=try fixture().card
        func save(_ value:AccountProfile) throws {
            let revision=AccountRevision(profile:value,archived:false,parent:journal.accountRequests?[value.id],revision:journal.history.count)
            let command=try journal.accountMutation(revision,request:financeID())
            _=try journal.apply(command,sync:false)
        }
        for day in [0,32] {
            card.dueDay=day
            XCTAssertThrowsError(try save(card))
        }
        var asset=try fixture().asset
        asset.statementDay=15
        XCTAssertThrowsError(try save(asset))
        card.dueDay=nil
        card.statementDay=31
        try save(card)
        let first=try XCTUnwrap(journal.accountRequests?[card.id])
        card.dueDay=31
        try save(card)
        card.statementDay=nil
        try save(card)
        let replay=try JSONDecoder().decode(Journal.self,from:JSONEncoder().encode(journal)).verifiedReplay()
        XCTAssertEqual(replay.history[first]?.command.account?.profile.statementDay,31)
        XCTAssertNil(replay.history[first]?.command.account?.profile.dueDay)
        XCTAssertEqual(replay.accountProfile(card.id)?.profile,card)
        XCTAssertEqual(replay.ledger.transactions.count,1)
    }

    func testOpeningArchiveReplayAndStaleConcurrentSession() async throws {
        let f = try fixture(), service = try open(empty)
        defer { try? FileManager.default.removeItem(at: file) }
        let cancelled = try await preview(service, f.asset)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        for profile in [f.asset, f.card, f.unknown] {
            let draft = try await preview(service, profile)
            _ = try await service.confirmFromNativeView(draft)
        }
        let opened = try await service.snapshot()
        let totals = try opened.summary()
        XCTAssertEqual(totals.balances[f.asset.id], 100000)
        XCTAssertEqual(totals.balances[f.card.id], -20000)
        XCTAssertEqual(totals.knownAssets, 80000)
        XCTAssertEqual(totals.missingOpenings, [f.unknown.id])
        XCTAssertNil(totals.netAssets)
        XCTAssertEqual([totals.income, totals.expense, totals.cashFlow], [0, 0, 0])
        XCTAssertEqual(opened.ledger.transactions.count, 2)
        for tx in opened.ledger.transactions {
            for replacement in [nil, tx] {
                let change = Revision(txID: tx.id, parent: opened.heads[tx.id], replacement: replacement)
                let unsafe = Mutation(requestID: financeID(), bookID: opened.bookID, currency: .CNY, changes: [change])
                do { _ = try await service.prepare(unsafe); XCTFail() } catch FinanceError.denied {}
            }
        }
        var form = Booking(account: f.asset.id, counterparty: "food", amount: "38", date: "2024-01-31")
        XCTAssertThrowsError(try form.command(in: opened))
        form.date = f.asset.day
        let expense = try await service.prepare(form.command(in: opened))
        _ = try await service.confirmFromNativeView(expense)
        let spent = try await service.snapshot()
        let stale = try open(spent)
        let old = try await stale.prepare(form.command(in: spent))
        var edited = f.asset
        edited.alias = "更新后的别名"
        edited.suffix = "0099"
        let freeze = try await preview(service, edited, archive: true)
        XCTAssertEqual(freeze.before, freeze.after)
        _ = try await service.confirmFromNativeView(freeze)
        let bytes = try Data(contentsOf: file)
        do { _ = try await stale.confirmFromNativeView(old); XCTFail() } catch FinanceError.stale {}
        do { _ = try await stale.snapshot(); XCTFail() } catch FinanceError.stale {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let box = try AES.GCM.SealedBox(combined: bytes)
        let raw = try AES.GCM.open(box, using: key, authenticating: service.session.storageBinding)
        let archived = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertThrowsError(try form.command(in: archived))
        XCTAssertEqual(archived.accountLabel(edited.id), edited.label)
        XCTAssertEqual(try archived.summary().knownAssets, 76200)
        XCTAssertEqual(try archived.summary().expense, 3800)
        let backup = try await service.beginLocalBackup()
        let archive = try await service.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let restored = try JSONDecoder().decode(AppleBackup.self, from: BackupContainer.open(archive, material: backup.material))
        _ = try restored.inspect(scope: service.session.scope)
        XCTAssertEqual(try restored.journal.verifiedReplay().archived, [edited.id])
        let resume = try await preview(service, edited)
        _ = try await service.confirmFromNativeView(resume)
        let active = try await service.snapshot()
        _ = try form.command(in: active.verifiedReplay())
    }

    func testProfileValidationSignedAndZeroBalances() throws {
        let f = try fixture()
        for amount in ["0", "-100"] {
            var profile = f.card
            profile.balance = amount
            let revision = AccountRevision(profile: profile, archived: false, parent: nil, revision: 0)
            var journal = empty
            let command = try journal.accountMutation(revision, request: financeID())
            _ = try journal.apply(command, sync: false)
            XCTAssertEqual(journal.ledger.transactions.count, amount == "0" ? 0 : 1)
            XCTAssertEqual(try journal.summary().balances[profile.id], amount == "0" ? 0 : 100)
            let invalid = AccountRevision(profile: f.card, archived: false, parent: command.requestID, revision: 1)
            XCTAssertThrowsError(try journal.accountMutation(invalid, request: financeID()))
        }
        func reject(_ profile: AccountProfile) {
            let revision = AccountRevision(profile: profile, archived: false, parent: nil, revision: 0)
            XCTAssertThrowsError(try empty.accountMutation(revision, request: financeID()))
        }
        var profile = f.card
        profile.liquid = true
        reject(profile)
        profile = f.asset
        profile.suffix = "０１２３"
        reject(profile)
        profile = f.asset
        for value in ["-0", "01", "+10", "-9223372036854775808"] { profile.balance = value; reject(profile) }
        profile = f.asset
        for name in ["   ", "a\u{7f}", String(repeating: "😀", count: 81)] { profile.alias = name; reject(profile) }
    }

    func testSharedOpeningBoundaryVectors() throws {
        let f = try fixture()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "account-boundaries-v1", withExtension: "json"))
        struct Boundaries: Decodable {
            let invalid: [[String: String]]
            let negativeAsset, positiveDebt, negativeDebt: [Entry]
        }
        let values = try JSONDecoder().decode(Boundaries.self, from: Data(contentsOf: url))
        let asset = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(f.asset)) as? [String: Any])
        func create(_ profile: AccountProfile, in book: Journal) throws -> Mutation {
            try book.accountMutation(.init(profile: profile, archived: false, parent: nil, revision: book.history.count),
                                     request: financeID())
        }
        for invalid in values.invalid {
            var object = asset
            for (key, value) in invalid { object[key] = value }
            let profile = try JSONDecoder().decode(AccountProfile.self, from: JSONSerialization.data(withJSONObject: object))
            XCTAssertThrowsError(try create(profile, in: empty))
        }
        var negative = f.asset
        negative.balance = "-100000"
        negative.day = "0001-01-01"
        var credit = f.card
        credit.balance = "-20000"
        credit.day = "9999-12-30"
        for (profile, expected) in [(negative, values.negativeAsset), (f.card, values.positiveDebt), (credit, values.negativeDebt)] {
            let change = try XCTUnwrap(create(profile, in: empty).changes.first)
            XCTAssertEqual(change.txID, profile.id)
            XCTAssertEqual(change.replacement?.id, profile.id)
            XCTAssertEqual(change.replacement?.entries, expected)
        }
        var zero = f.asset
        zero.balance = "0"
        for profile in [zero, f.unknown] {
            XCTAssertTrue(try create(profile, in: empty).changes.isEmpty)
            var invalid = empty
            invalid.archived.insert("opening")
            XCTAssertThrowsError(try create(profile, in: invalid))
        }
    }

    func testRequestIDOpeningReplaysWithoutRewritingHistory() throws {
        let profile = try fixture().asset
        let id = profile.id, request = financeID()
        var book = empty
        let input = AccountRevision(profile: profile, archived: false, parent: nil, revision: 0)
        let command = try book.accountMutation(input, request: request)
        let head = try book.apply(command, sync: false)
        // Model the prior on-disk form without accepting its convention for a new posting.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(book)) as? [String: Any])
        let oldEntry = try profile.opening(request, in: empty, legacy: true)
        var history = try XCTUnwrap(old["history"] as? [String: [String: Any]])
        var previous = AccountRevision(profile: profile, archived: false, parent: nil, revision: 0)
        previous.openingRule = nil
        let priorCommand = Mutation(requestID: request, bookID: book.bookID, currency: .CNY, changes: oldEntry, account: previous)
        history[request]?["command"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(priorCommand))
        old["history"] = history
        old["heads"] = [request: head]
        old["protectedOpenings"] = [request]
        var ledger = book.ledger
        ledger.transactions = oldEntry.compactMap(\.replacement)
        old["ledger"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ledger))
        let saved = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: old)).verifiedReplay()
        XCTAssertEqual(saved.ledger.transactions.first?.id, request)
        XCTAssertEqual(saved.protectedOpenings, [request])
        XCTAssertEqual(try saved.summary().balances[id], 100000)
        var blank = empty
        XCTAssertThrowsError(try blank.apply(priorCommand, sync: false))
    }
}
#endif
