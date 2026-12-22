#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ClaimApprovalTests: XCTestCase, @unchecked Sendable {
    func testReviewedActionsKeepOriginalCashRows() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true,reviewDraftEnabled:true)
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",
            accounts:["due":.asset,"bank":.asset,"food":.expense],liquid:["bank"])
        for (id,lines) in try [("advance",[Entry("due",1000),Entry("bank",-1000)]),
                           ("paid",[Entry("bank",600),Entry("due",-600)]),
                           ("converted",[Entry("food",400),Entry("due",-400)])] {
            let item=try Posting(id:id,business_date:"2026-12-01",entries:lines)
            let change=Revision(txID:id,parent:nil,replacement:item)
            _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[change]),sync:false)
        }
        let service=FinanceService(isolated:journal,file:root.appendingPathComponent("ledger"),session:session,testKey:SymmetricKey(size:.bits256))
        let doc=try await service.prepareOriginal(Data("proof".utf8))
        try await service.confirmOriginal(doc.id)
        func act(_ action:String,_ payment:String?=nil,allowed:Bool=true) async throws {
            let before=try await service.snapshot()
            var rows=[String:ExpenseClaim.Allocation]()
            var args:[String:Any]=["action":action,"expense_ids":["e1"]]
            if let payment {
                rows["s1"] = .init(transaction:payment,minor:payment=="paid" ? "600":"400")
                args["settlement_ids"]=["s1"]
            }
            if action=="create" { args["document_ids"]=["d1"] }
            let permission=ClaimPermission(action:action,receivable:"due",id:"claim1",parent:before.claimHead,
                expenses:["e1":.init(transaction:"advance",minor:"1000")],settlements:rows,
                documents:action=="create" ? ["d1":doc.id]:[:])
            let grant=try await service.authorizeReviewFromNativeView(scope:scope,book:before.bookID,revision:before.history.count,
                                                                      permission:.claim(permission))
            let data=try JSONSerialization.data(withJSONObject:["tool":"finance.claim.prepare","arguments":args])
            let status=await service.requestBooking(data,scope:scope,grant:grant)
            if !allowed { XCTAssertNil(status.card_ref);return }
            XCTAssertEqual(status.action,"finance.claim.prepare")
            let ref=try XCTUnwrap(status.card_ref)
            let details=try await service.planForNativeView(ref,scope:scope,grant:grant)
            XCTAssertTrue(details?.contains("不代为提交")==true)
            try await service.confirmBookingFromNativeView(ref,scope:scope,grant:grant)
        }
        try await act("create")
        try await act("return",allowed:false)
        try await act("submit")
        try await act("return")
        try await act("settle","paid",allowed:false)
        try await act("submit")
        try await act("settle","converted",allowed:false)
        try await act("self_pay","paid",allowed:false)
        try await act("settle","paid")
        try await act("self_pay","converted")
        let last=try await service.snapshot()
        let balance=try XCTUnwrap(last.currentClaims(available:[doc.id]).balances["claim1"])
        XCTAssertEqual(balance.received,600)
        XCTAssertEqual(balance.personal,400)
        XCTAssertEqual(balance.outstanding,0)
        XCTAssertTrue(balance.completeDocuments)
        XCTAssertEqual(last.ledger.transactions.count,3)
        let plan=MonthlyPlan(id:"due",version:"1",anchor:"2026-12-03",through:"2026-12-03",currency:.CNY,minor:600,
                             funding:"bank",target:"food",reminderDevice:"d",leadDays:0,recurrence:"once")
        let schedule=try last.scheduleRevision(PaymentSchedule(plan))
        let schedulePreview=try await service.prepare(Mutation(requestID:financeID(),bookID:last.bookID,currency:.CNY,changes:[],schedule:schedule))
        _=try await service.confirmFromNativeView(schedulePreview)
        let scenario=CashScenario(id:financeID(),name:"demo",currency:.CNY,opening:"80",verified:true,
                                  months:[[.init(id:financeID(),kind:.expense,amount:"100",settled:false)],[]])
        let scenarioPreview=try await service.prepareScenario(scenario,expectedHead:nil)
        let version=try await service.confirmFromNativeView(scenarioPreview)
        let snapshot=try await service.snapshot()
        let read=try await service.authorizeSummaryFromNativeView(scope:scope,book:last.bookID)
        for (kind,line) in [("claim","本期回款 600"),("assets","期末账面净资产 -400"),
                            ("plan","本期到期未付 600"),("scenario","2027-01 模拟期末 -20")] {
            let end=kind=="scenario" ? "2027-02-01":"2027-01-01"
            let input=NativeRead(tool:"finance.report",alias:"bk",from:"2026-12-01",until:end,accounts:["a":"bank"],categories:[:],
                                 reportKind:kind,assumption:"ref",scenario:scenario.id,version:version)
            var args:[String:Any]=["kind":kind,"book_ids":["bk"],"period":["from":"2026-12-01","to_exclusive":end],"report_currency":"CNY"]
            if kind=="scenario" { args["assumptions_ref"]="ref" }
            for allowed in [false,true] {
                args["report_currency"]=allowed ? "CNY":"USD"
                let raw=try JSONSerialization.data(withJSONObject:["tool":"finance.report","arguments":args])
                let token=try await service.authorizeReadFromNativeView(input,grant:read,revision:snapshot.history.count)
                let card=await service.requestNativeRead(raw,grant:token)
                if allowed {
                    let page=try await service.openNativeRead(XCTUnwrap(card.card_ref),grant:token)
                    XCTAssertTrue(page.lines.contains(line))
                } else { XCTAssertEqual(card.status,"DENIED") }
            }
        }
        let unchanged=try await service.snapshot()
        XCTAssertEqual(unchanged.history.count,snapshot.history.count)
    }

    func testPreferenceDraftPreservesOtherRules() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let old=BookPreferences.Rule(merchant:"旧商户",funding:"bank",category:"food",priority:1,enabled:false)
        let active=BookPreferences.Rule(merchant:"合成商户",funding:"bank",category:"food",priority:2)
        let saved=PreferenceRevision(action:.replace,parent:nil,snapshot:BookPreferences(grain:.day,rules:[old,active]))
        _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],preferences:saved),sync:false)
        let first=journal.preferenceHistory.first?.id
        let display=LocalReviewPermission.display("w",.week,first)
        let data=Data(#"{"tool":"finance.preference.prepare","arguments":{"change":{"action":"set","scope":"display","value_id":"w"}}}"#.utf8)
        let next=try display.draft(data,in:journal)
        _=try journal.apply(next.command,sync:false)
        let remove=Data(#"{"tool":"finance.preference.prepare","arguments":{"change":{"action":"delete","id":"r1"}}}"#.utf8)
        XCTAssertThrowsError(try LocalReviewPermission.removeRule("r1",active.id,first).draft(remove,in:journal))
        let permission=LocalReviewPermission.removeRule("r1",active.id,journal.preferenceHistory.first?.id)
        let last=try permission.draft(remove,in:journal)
        _=try journal.apply(last.command,sync:false)
        XCTAssertEqual(journal.preferences.grain,.week)
        XCTAssertEqual(journal.preferences.rules,[old])
        XCTAssertEqual(journal.preferenceHistory.count,3)
    }

    func testClaimOriginalRequiresCurrentMembership() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(financeID())
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = try ClaimSample.load()
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: try source.journal(3), file: root.appendingPathComponent("ledger"),
                                     session: session, testKey: SymmetricKey(size: .bits256))
        let bytes = Data("private voucher".utf8)
        let doc = try await service.prepareOriginal(bytes)
        try await service.confirmOriginal(doc.id)
        var claims = source.plan(3)
        claims[0].documents = [doc.id]
        let draft = try await service.prepareClaims(claims)
        _ = try await service.confirmFromNativeView(draft)
        let saved = try await service.snapshot()
        let version = try XCTUnwrap(saved.claimRevisionID)
        for bad in [FinanceService.ClaimDocument(revision: version, claim: "other", blob: doc.id),
                    .init(revision: financeID(), claim: claims[0].id, blob: doc.id)] {
            do { _ = try await service.beginOriginalExport(doc.id, claim: bad); XCTFail() } catch FinanceError.stale {}
        }
        let choice = FinanceService.ClaimDocument(revision: version, claim: claims[0].id, blob: doc.id)
        let item = try await service.beginOriginalExport(doc.id, claim: choice)
        let archive = try await service.confirmOriginalExport(item.id, reentered: item.material)
        XCTAssertEqual(try BackupContainer.open(archive, material: item.material).suffix(bytes.count), bytes)
        do { _ = try await service.confirmOriginalExport(item.id, reentered: item.material); XCTFail() } catch FinanceError.stale {}
    }

    func testMissingOriginalInvalidatesApproval() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(financeID())
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = try ClaimSample.load()
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: try source.journal(3), file: root.appendingPathComponent("ledger"),
                                     session: session, testKey: SymmetricKey(size: .bits256))
        let doc = try await service.prepareOriginal(Data("synthetic voucher".utf8))
        try await service.confirmOriginal(doc.id)
        var claims = source.plan(3)
        claims[0].documents = [doc.id]
        let draft = try await service.prepareClaims(claims)
        XCTAssertNotNil(draft.claimDocuments[doc.id])
        let vault = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("originals-") })
        try fm.moveItem(at: vault, to: root.appendingPathComponent("offline"))
        do { _ = try await service.confirmFromNativeView(draft); XCTFail() } catch FinanceError.stale {}
        let after = try await service.snapshot()
        XCTAssertNil(after.claimHead)
    }

    func testApprovedClaimsReopenAndRecheck() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        func open(_ j: Journal) throws -> FinanceService {
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: j, file: file, session: session, testKey: key)
        }
        let binding = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true).storageBinding
        func reopen() throws -> Journal {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let bytes = try AES.GCM.open(sealed, using: key, authenticating: binding)
            return try JSONDecoder().decode(Journal.self, from: bytes)
        }
        let source = try ClaimSample.load()
        let sample = try source.journal(3)
        let first = try open(sample)
        var claims = source.plan(3)
        claims[0].due = "2025-02-29"
        XCTAssertThrowsError(try sample.claimRevision(claims))
        claims[0].due = "2024-03-31"
        claims[0].status = .submitted
        let cancelled = try await first.prepareClaims(claims)
        await first.cancel()
        do { _ = try await first.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let preview = try await first.prepareClaims(claims)
        let op = try await first.confirmFromNativeView(preview)
        let retry = try await first.confirmFromNativeView(preview)
        XCTAssertEqual(op, retry)
        await first.lock()
        let saved = try reopen()
        XCTAssertEqual(saved.history.count, 2)
        let replay = try saved.verifiedReplay()
        XCTAssertEqual(replay.history[preview.command.requestID]?.command.claims?.claims[0].status, .submitted)
        XCTAssertEqual(try replay.currentClaims().balances["trip"]?.progress, "已结清")
        XCTAssertEqual(try replay.currentClaims().balances["other"]?.progress, "已转自费")
        XCTAssertEqual(try saved.currentClaims().balances["trip"]?.outstanding, 0)
        XCTAssertEqual(try saved.currentClaims().balances["trip"]?.missingDocuments, ["d1","d2"])
        let service = try open(saved)
        func reverse(_ id: String) async throws {
            let undo = Mutation(requestID: financeID(), bookID: saved.bookID, currency: .CNY,
                                changes: [Revision(txID: id, parent: saved.heads[id], replacement: nil)])
            let draft = try await service.prepare(undo)
            _ = try await service.confirmFromNativeView(draft)
        }
        try await reverse("r2")
        let partial = try reopen().currentClaims(available: ["d1","d2"])
        XCTAssertEqual(partial.balances["trip"]?.outstanding, 30000)
        XCTAssertEqual(partial.staleTransactions, ["r2"])
        let recovery = try BackupSummary(journal: reopen().verifiedReplay(), sourceAvailable: false, epoch: "1", olderEpoch: false)
        XCTAssertTrue(recovery.reviewClaims)
        XCTAssertTrue(recovery.outstanding.isEmpty)
        XCTAssertEqual(recovery.timeline.last?.reversals, 1)
        XCTAssertEqual(partial.balances["trip"]?.progress, "部分到账")
        XCTAssertTrue(try XCTUnwrap(partial.balances["trip"]).completeDocuments)
        do { _ = try await service.prepareClaims(claims); XCTFail() } catch FinanceError.invalid {}
        try await reverse("a")
        let stale = try reopen().currentClaims()
        XCTAssertNil(stale.balances["trip"])
        XCTAssertEqual(stale.staleTransactions, ["r2", "a"])
        XCTAssertEqual(stale.balances["other"]?.personal, 30000)
        XCTAssertEqual(try reopen().summary().expense, 30000)
    }
}
#endif
