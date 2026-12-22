#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class MonthCycleTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        let currency: Currency
        let accounts: [String: AccountKind]
        let liquid: Set<String>
        let from_day, until: String
        let transactions: [Posting]
        let correction: Posting
        let checkpoints: [[String: String]]
    }

    private func check(_ statement: Statement, _ checkpoint: [String: String]) throws {
        var actual = ["income": String(statement.income), "expense": String(statement.expense),
                      "net": String(try XCTUnwrap(statement.netAssets))]
        for account in ["bank", "cash", "card", "receivable", "broker"] {
            actual[account] = String(try XCTUnwrap(statement.balances[account]))
        }
        XCTAssertEqual(actual, checkpoint)
    }

    func testDecemberWithClaimsInvestmentsAndFreshDevice() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "month-cycle-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var accounts = f.accounts
        accounts["securities"] = .asset
        accounts["gain"] = .income
        let seed = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: accounts, liquid: f.liquid)
        func open(_ device: String) throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: "42", device: device, session: financeID(), epoch: "1", generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: seed, file: folder.appendingPathComponent(device), session: session, sourceKey: SymmetricKey(size: .bits256))
        }
        let origin = try open("origin")
        let marker="local-private-"+financeID()
        let subject=origin.session.scope
        let mail=FinanceSelectedMail(owner:subject.owner,epoch:subject.epoch,sessionID:subject.session,
                                      mailbox:"test@example.invalid",sender:"sender@example.invalid",date:Date()) { marker }
        let review=try await origin.authorizeSelectedMail(mail)
        mail.revoke()
        await origin.revokeSelectedMail(mail)
        do { try await origin.confirmSelectedMail(mail,id:review.id);XCTFail() } catch {}
        let originalIDs=try await origin.originalIDs()
        XCTAssertTrue(originalIDs.isEmpty)
        var documents = [String]()
        for label in ["synthetic-receipt-A","synthetic-receipt-B"] {
            let file = try await origin.prepareOriginal(Data(label.utf8))
            try await origin.confirmOriginal(file.id)
            documents.append(file.id)
        }
        var heads = [String: String]()
        for (i, tx) in f.transactions.enumerated() {
            let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                                   changes: [.init(txID: tx.id, parent: nil, replacement: tx)])
            let draft = try await origin.prepare(command)
            heads[tx.id] = try await origin.confirmFromNativeView(draft)
            try check(draft.after, f.checkpoints[i])
            if (7...9).contains(i) {
                let links: [ExpenseClaim.Allocation] = [.init(transaction: f.transactions[8].id, minor: "50000"),
                                                       .init(transaction: f.transactions[9].id, minor: "30000")]
                let claim = ExpenseClaim(id: "trip", receivable: "receivable",
                    lines: [.init(transaction: f.transactions[7].id, minor: "80000")],
                    settlements: Array(links.prefix(i-7)), documents: documents, status: .submitted, due: "2026-12-31")
                let review = try await origin.prepareClaims([claim])
                XCTAssertEqual(review.claimDocuments.count, 2)
                _ = try await origin.confirmFromNativeView(review)
                let saved = try await origin.snapshot()
                let balance = try saved.currentClaims().balances["trip"]
                XCTAssertEqual(balance?.outstanding, [Int64(80000),30000,0][i-7])
            }
        }
        let trades: [Trade?] = [
            Trade(id: "buy",date: "2026-12-26",kind: .buy,units: "10",gross: "10000",fee: "200"),
            Trade(id: "sell",date: "2026-12-27",kind: .sell,units: "4",gross: "4800",fee: "100"),
            Trade(id: "dividend",date: "2026-12-28",kind: .dividend,units: "0",gross: "300",fee: "0"),nil]
        var parent: String?
        for trade in trades {
            let price = trade == nil ? Holding.Price(date: "2026-12-31", source: "manual", minor: 1200) : nil
            let item = Investment(key: .init(account: "securities",instrument: "synthetic",currency: .CNY),
                                  scale: 0,cash: "broker",income: "gain",trade: trade,quote: price,parent: parent)
            let current = try await origin.snapshot()
            let draft = try await origin.prepare(current.investmentMutation(item,request: trade?.id ?? financeID()))
            parent = try await origin.confirmFromNativeView(draft)
        }
        var input = MonthReport.Inputs(month: "2026-12", display: .CNY)
        let first = try await origin.prepareMonthReport(input)
        _ = try await origin.confirmFromNativeView(first)
        input.previous = first.command.report?.id
        XCTAssertEqual(first.command.report?.translatedClosing, 888800)
        let edit = Mutation(requestID: financeID(),bookID: seed.bookID,currency: .CNY,
                            changes: [.init(txID: f.correction.id,parent: heads[f.correction.id],replacement: f.correction)])
        let change = try await origin.prepare(edit)
        _ = try await origin.confirmFromNativeView(change)
        let second = try await origin.prepareMonthReport(input)
        _ = try await origin.confirmFromNativeView(second)
        let revised = try XCTUnwrap(second.command.report)
        XCTAssertEqual(revised.translatedClosing, 888600)
        XCTAssertEqual(revised.statement.income, 800920)
        XCTAssertEqual(revised.statement.expense, 13400)
        XCTAssertEqual(revised.statement.balances["broker"], 5000)
        XCTAssertEqual(revised.statement.balances["securities"], 6120)
        let denied=await origin.requestSummary(scope:subject,book:seed.bookID,grant:nil)
        XCTAssertEqual(denied.status.rawValue,"SCOPE_DENIED")
        let consent=try await origin.authorizeSummaryFromNativeView(scope:subject,book:seed.bookID)
        let card=await origin.requestSummary(scope:subject,book:seed.bookID,grant:consent)
        let ref=try XCTUnwrap(card.card_ref)
        let answer=try await origin.summaryForNativeView(ref,scope:subject,book:seed.bookID,grant:consent)
        XCTAssertEqual(answer.expense,13400)
        await origin.revokeSummaryAccess()
        do { _=try await origin.summaryForNativeView(ref,scope:subject,book:seed.bookID,grant:consent);XCTFail() } catch {}
        let blocked=await origin.requestBooking(Data(marker.utf8),scope:subject,grant:nil)
        XCTAssertEqual(blocked.status,"DENIED")
        for raw in try [JSONEncoder().encode(card),JSONEncoder().encode(blocked),JSONEncoder().encode(denied)] {
            let fields=try XCTUnwrap(JSONSerialization.jsonObject(with:raw) as? [String:String])
            XCTAssertTrue(Set(fields.keys).isSubset(of:["action","status","card_ref"]))
            for token in [marker,seed.bookID]+documents { XCTAssertNil(raw.range(of:Data(token.utf8))) }
        }
        let draft = try await origin.beginLocalBackup(includingOriginals: true)
        let archive = try await origin.confirmLocalBackup(id: draft.id,reentered: draft.material)
        await origin.lock()
        let fresh = try open(financeID())
        let identity=fresh.session.scope
        let barrier=try IsolatedEpoch(scope:identity,file:folder.appendingPathComponent("epoch"),key:SymmetricKey(size:.bits256),current:{ identity })
        try fresh.session.bind(barrier)
        let signer=Curve25519.Signing.PrivateKey()
        let network=SyntheticFinancePull(scope:identity,signer:signer) { request in
            if request.path.hasSuffix("/challenge") {
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["userId":"42","challenge":financeID(),"epoch":"1"]])
            }
            XCTAssertNotNil(request.headers["X-Finance-Signature"])
            if request.path.hasSuffix("/reset") {
                return try JSONSerialization.data(withJSONObject:["code":0,"data":["epoch":"2","receipt":financeID()]])
            }
            guard request.path.contains("/pull?") else { throw FinanceError.invalid }
            return Data(#"{"code":0,"data":{"records":[],"nextCursor":"0","highWater":"0","hasMore":false}}"#.utf8)
        }
        let receiving=try SyntheticInboxAccess(session:fresh.session,activeDeviceKey:signer.publicKey.rawRepresentation,
                                                transport:network,receiveAllowed:true)
        let receive=try await fresh.reviewInbox(receiving)
        _=try await fresh.confirmInbox(receive.ticket,access:receiving)
        receiving.revoke()
        let restore = try await fresh.prepareReadOnlyRestore(archive,material: draft.material)
        XCTAssertEqual(restore.preview.operationCount, 21)
        XCTAssertEqual(restore.preview.originalIDs?.sorted(), documents.sorted())
        XCTAssertEqual(restore.preview.outstanding["trip"], 0)
        XCTAssertEqual(restore.preview.positions.first?.realized, 620)
        XCTAssertEqual(restore.preview.positions.first?.dividends, 300)
        try await fresh.confirmReadOnlyRestore(id: restore.id)
        let activation = try await fresh.previewCopySwitch(id: restore.id,material: draft.material)
        let result = try await fresh.confirmCopySwitch(activation.id,material: draft.material)
        XCTAssertEqual(result.view.statement.netAssets, 887520)
        await fresh.endCopyReview()
        let master = SymmetricKey(size: .bits256)
        let branchFolder = folder.appendingPathComponent("branches")
        func host() throws -> WritableBranches {
            try WritableBranches(session: fresh.session, root: branchFolder, master: master, book: seed.bookID)
        }
        let branches = try host()
        let candidate = try await branches.prepare(archive, material: draft.material)
        try await branches.confirm(candidate.token)
        let active = try await branches.current()
        let extra = try Posting(id: financeID(), business_date: "2026-12-31", entries: [Entry("food", 55), Entry("bank", -55)])
        let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                               changes: [.init(txID: extra.id, parent: nil, replacement: extra)])
        let preview = try await active.prepare(command)
        _ = try await active.confirmFromNativeView(preview)
        let copy = try await active.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(copy.preview.operationCount, 22)
        XCTAssertEqual(copy.preview.originalIDs?.sorted(), documents.sorted())
        XCTAssertEqual(copy.preview.outstanding["trip"], 0)
        XCTAssertEqual(copy.preview.positions.first?.realized, 620)
        XCTAssertEqual(copy.preview.positions.first?.dividends, 300)
        _ = try await active.confirmLocalBackup(id: copy.id, reentered: copy.material)
        try await branches.close()
        let reopened = try host()
        let old = try await reopened.current()
        let saved = try await old.snapshot()
        XCTAssertEqual(try saved.summary().expense, 13455)
        let again = try await reopened.prepare(archive, material: draft.material)
        try await reopened.confirm(again.token)
        let prior = try await reopened.current().snapshot()
        XCTAssertEqual(try prior.summary().expense, 13400)
        do { _ = try await old.snapshot(); XCTFail() } catch {}
        let undo = try await reopened.prepareRollback(material: draft.material)
        try await reopened.confirm(undo.token)
        let final = try await reopened.current().snapshot()
        XCTAssertEqual(try final.summary().expense, 13455)
        try await reopened.close()
        let empty = try await fresh.snapshot()
        XCTAssertTrue(empty.history.isEmpty)
        let reset=try barrier.preview()
        _=try await barrier.confirm(reset,confirmation:"CLEAR FINANCE",transport:network,reauthenticate:{ "synthetic" })
        do { _=try await fresh.snapshot();XCTFail() } catch FinanceError.locked {}
        do { _=try await fresh.previewLocalBackup(archive,material:draft.material);XCTFail() } catch {}
    }

    func testMonthCycleAcrossEncryptedReopenAndReadOnlyRecovery() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "month-cycle-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        guard f.transactions.count == 11, f.checkpoints.count == 12 else { return XCTFail() }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(financeID(), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("journal")
        let key = SymmetricKey(size: .bits256)
        func session(_ generation: UInt64) throws -> FinanceSession {
            let scope = FinanceSession.Scope(owner: "42", device: "d", session: financeID(), epoch: "1", generation: generation)
            return try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        }
        let book = Journal(currency: f.currency, timezone: "Asia/Shanghai", accounts: f.accounts, liquid: f.liquid)
        let first = try FinanceService(isolated: book, file: file, session: session(1), testKey: key)
        var heads = [String: String]()
        for (i, tx) in f.transactions.enumerated() {
            let mutation = Mutation(requestID: financeID(), bookID: book.bookID, currency: f.currency,
                                    changes: [Revision(txID: tx.id, parent: nil, replacement: tx)])
            if i == 0 {
                let cancelled = try await first.prepare(mutation)
                await first.cancel()
                do { _ = try await first.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
                XCTAssertFalse(fm.fileExists(atPath: file.path))
            }
            let draft = try await first.prepare(mutation)
            try check(draft.after, f.checkpoints[i])
            let operation = try await first.confirmFromNativeView(draft)
            heads[tx.id] = operation
            if i == 0 {
                let repeated = try await first.confirmFromNativeView(draft)
                XCTAssertEqual(repeated, operation)
            }
            let current = try await first.snapshot()
            XCTAssertEqual(current.history.count, i + 1)
            try check(current.summary(), f.checkpoints[i])
        }
        var inputs = MonthReport.Inputs(month: String(f.from_day.prefix(7)), display: f.currency)
        let report = try await first.prepareMonthReport(inputs)
        let old = try XCTUnwrap(report.command.report)
        XCTAssertEqual(old.from, f.from_day)
        XCTAssertEqual(old.until, f.until)
        _ = try await first.confirmFromNativeView(report)
        await first.lock()

        let fresh = try session(2)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let clear = try AES.GCM.open(box, using: key, authenticating: fresh.storageBinding)
        let opened = try JSONDecoder().decode(Journal.self, from: clear).verifiedReplay()
        XCTAssertEqual(opened.reports, [old])
        let second = FinanceService(isolated: opened, file: file, session: fresh, testKey: key)
        let row = try XCTUnwrap(PostingSearch().results(in: opened).first { $0.id == f.correction.id })
        var edit = try Booking.edit(row, in: opened)
        edit.amount = f.currency.display(4000)
        let correction = try edit.command(in: opened)
        XCTAssertEqual(correction.changes.first?.parent, heads[f.transactions[2].id])
        XCTAssertEqual(correction.changes.first?.replacement, f.correction)
        let preview = try await second.prepare(correction)
        _ = try await second.confirmFromNativeView(preview)
        inputs.previous = old.id
        let revised = try await second.prepareMonthReport(inputs)
        let new = try XCTUnwrap(revised.command.report)
        _ = try await second.confirmFromNativeView(revised)
        let saved = try await second.snapshot()
        XCTAssertEqual(saved.history[old.id]?.command.report, old)
        XCTAssertEqual(saved.history[new.id]?.command.report, new)
        XCTAssertEqual(old.statement.expense, 13200)
        XCTAssertEqual(new.statement.expense, 13400)
        XCTAssertEqual(new.statement.expense - old.statement.expense, 200)
        XCTAssertEqual(try XCTUnwrap(new.statement.netAssets) - XCTUnwrap(old.statement.netAssets), -200)
        XCTAssertEqual(try new.changes(since: old), [f.correction.id])
        XCTAssertTrue(saved.ledger.transactions.contains(f.transactions[3]))
        try check(saved.summary(), f.checkpoints[11])
        try check(new.statement, f.checkpoints[11])

        let draft = try await second.beginLocalBackup()
        let archive = try await second.confirmLocalBackup(id: draft.id, reentered: draft.material)
        do {
            _ = try await second.prepareReadOnlyRestore(archive, material: BackupContainer.newRecoveryMaterial())
            XCTFail()
        } catch CryptoKitError.authenticationFailure {}
        let restore = try await second.prepareReadOnlyRestore(archive, material: draft.material)
        XCTAssertTrue(restore.preview.missingSourceKey)
        XCTAssertEqual(restore.preview.postingCount, 11)
        XCTAssertEqual(restore.preview.operationCount, 14)
        let activeBytes = try Data(contentsOf: file)
        try await second.confirmReadOnlyRestore(id: restore.id)
        let copy = try await second.openReadOnlyCopy(id: restore.id, material: draft.material)
        XCTAssertEqual(copy.summary, restore.preview)
        try check(copy.statement, f.checkpoints[11])
        XCTAssertEqual(try Data(contentsOf: file), activeBytes)
    }
}
#endif
