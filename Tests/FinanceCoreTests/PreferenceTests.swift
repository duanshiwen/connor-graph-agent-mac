#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class PreferenceTests: XCTestCase, @unchecked Sendable {
    func testRuleCorrectionOnlyChangesReviewedCategory() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense,"other":.expense],liquid:["bank"])
        let draft=ManualPosting(kind:.expense,funding:"bank",date:"2024-02-29",lines:[.init(account:"food",minor:"35")],
                                note:"备注",privateMerchant:"商户",paymentChannel:"渠道")
        let initial=try draft.command(in:journal)
        _=try journal.apply(initial,sync:false)
        let old=try XCTUnwrap(PostingSearch().results(in:journal).first)
        XCTAssertThrowsError(try journal.ruleCorrection(old))
        let winner=BookPreferences.Rule(merchant:"商户",funding:"bank",category:"other",priority:1)
        let value=BookPreferences(rules:[.init(merchant:"商户",category:"food",priority:2),winner])
        let change=PreferenceRevision(action:.replace,parent:nil,snapshot:value)
        _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],preferences:change),sync:false)
        let (command,detail)=try journal.ruleCorrection(old)
        XCTAssertTrue(detail.contains(winner.id))
        XCTAssertEqual(journal.ledger.transactions.first?.entries.first?.account,"food")
        _=try journal.apply(command,sync:false)
        let saved=try XCTUnwrap(journal.ledger.transactions.first)
        XCTAssertEqual(saved.entries.first?.account,"other")
        XCTAssertEqual(saved.entries.first?.amount,35)
        XCTAssertEqual(saved.privateMerchant,"商户")
        XCTAssertEqual(saved.paymentChannel,"渠道")
        XCTAssertEqual(saved.note,"备注")
        XCTAssertThrowsError(try journal.ruleCorrection(old))
        let current=try XCTUnwrap(PostingSearch().results(in:journal).first)
        XCTAssertThrowsError(try journal.ruleCorrection(current))
    }

    func testManualLabelsShareOneOperationAndSurviveReplay() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let a=BookPreferences.Label(name:"甲"),b=BookPreferences.Label(name:"乙")
        func save(_ labels:BookPreferences.Labels) throws {
            let snapshot=BookPreferences(labels:labels,grain:.week,rules:[])
            let revision=PreferenceRevision(action:.replace,parent:journal.preferenceHistory.first?.id,snapshot:snapshot)
            _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],preferences:revision),sync:false)
        }
        try save(.init(items:[a]))
        try save(.init(items:[a,b]))
        var draft=ManualPosting(kind:.expense,funding:"bank",date:"2024-02-29",lines:[.init(account:"food",minor:"150")])
        for invalid in [[a.id,a.id],[financeID()]] {
            draft.labelIDs=invalid
            XCTAssertThrowsError(try draft.command(in:journal))
        }
        draft.labelIDs=[b.id,a.id]
        let command=try draft.command(in:journal)
        let version=try journal.apply(command,sync:false)
        XCTAssertEqual(try journal.apply(command,sync:false),version)
        XCTAssertEqual(journal.history.count,3)
        XCTAssertEqual(journal.preferences.labels?.links.map(\.version),[version,version])
        XCTAssertEqual(try PostingSearch(activeLabel:"甲").results(in:journal).count,1)
        var updated=try XCTUnwrap(journal.preferences.labels)
        updated.items[0].archived=true
        try save(updated)
        XCTAssertThrowsError(try draft.command(in:journal))
        let copy=try JSONDecoder().decode(Journal.self,from:JSONEncoder().encode(journal)).verifiedReplay()
        XCTAssertEqual(copy.preferences.labels,updated)
        XCTAssertEqual(try PostingSearch(activeLabel:"乙").results(in:copy).count,1)
    }

    func testManyLabelsStayBoundToReviewedPostings() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        func write(_ id:String,_ amount:Int64) throws {
            let row=try Posting(id:id,business_date:"2024-02-29",entries:[Entry("food",amount),Entry("bank",-amount)])
            let op=Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                            changes:[Revision(txID:id,parent:journal.heads[id],replacement:row)])
            _=try journal.apply(op,sync:false)
        }
        func apply(_ labels:BookPreferences.Labels) throws {
            let next=BookPreferences(labels:labels,grain:.week,rules:[])
            let revision=PreferenceRevision(action:.replace,parent:journal.preferenceHistory.first?.id,snapshot:next)
            let op=Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],preferences:revision)
            _=try journal.apply(op,sync:false)
        }
        try write("a",100)
        try write("b",123)
        var labels=BookPreferences.Labels()
        let a=BookPreferences.Label(name:"项目"),b=BookPreferences.Label(name:"差旅")
        labels.items=[a,b]
        XCTAssertThrowsError(try apply(labels))
        labels.items=[a]
        try apply(labels)
        labels.items.append(.init(name:"项目"))
        XCTAssertThrowsError(try apply(labels))
        labels.items=[a,b]
        try apply(labels)
        for (tag,id) in [(a,"a"),(a,"b"),(b,"a")] {
            labels.links.append(.init(label:tag.id,transaction:id,version:try XCTUnwrap(journal.heads[id])))
            try apply(labels)
        }
        let allowed=LocalReviewPermission.suggestion(alias:"t",scope:"tag",target:a.id,parent:journal.preferenceHistory.first?.id)
        let raw=Data(#"{"tool":"finance.preference.prepare","arguments":{"change":{"action":"set","scope":"tag","value_id":"t"}}}"#.utf8)
        let hint=try allowed.draft(raw,in:journal)
        _=try journal.apply(hint.command,sync:false)
        XCTAssertEqual(journal.preferences.suggestedTag,a.id)
        XCTAssertThrowsError(try allowed.draft(raw,in:journal))
        let read=NativeRead(tool:"finance.preference.list",alias:"bk",from:"2024-02-01",until:"2024-03-01",
                            accounts:[:],categories:[:],preference:"tag",tags:["t":a.id])
        var filter:Data?
        let request=Data(#"{"tool":"finance.preference.list","arguments":{"scope":"tag"}}"#.utf8)
        let response=try read.render(request,journal,cursor:nil,offset:0,filter:&filter)
        XCTAssertEqual(response.lines,["t · 项目"])
        XCTAssertEqual(try PostingSearch(activeLabel:"项目").results(in:journal).count,2)
        let old=labels.links[0]
        try write("a",400)
        XCTAssertNotEqual(old.version,journal.heads["a"])
        XCTAssertTrue(try PostingSearch(activeLabel:"差旅").results(in:journal).isEmpty)
        labels.links[0] = .init(label:a.id,transaction:"a",version:try XCTUnwrap(journal.heads["a"]))
        try apply(labels)
        labels.links.removeLast()
        try apply(labels)
        labels.items[0].archived=true
        try apply(labels)
        XCTAssertTrue(try PostingSearch(activeLabel:"项目").results(in:journal).isEmpty)
        var bad=labels
        bad.links[0]=old
        XCTAssertThrowsError(try apply(bad))
        let bytes=try JSONEncoder().encode(journal)
        let restored=try JSONDecoder().decode(Journal.self,from:bytes).verifiedReplay()
        XCTAssertEqual(restored.preferences.labels,labels)
        XCTAssertEqual(try restored.summary().expense,523)
    }

    func testCategoryGroupsRejectCyclesAndCrossDirection() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense,
                            "meal":.expense,"spend":.expense,"salary":.income],liquid:["bank"])
        func move(_ child:String,_ parent:String?) throws {
            var prefs=journal.preferences
            var tree=prefs.parents ?? [:]
            tree[child]=parent
            prefs.parents=tree
            let action=PreferenceRevision(action:.replace,parent:journal.preferenceHistory.first?.id,snapshot:prefs)
            let cmd=Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],preferences:action)
            _=try journal.apply(cmd,sync:false)
        }
        try move("meal","food")
        try move("food","spend")
        var populated=journal
        let tx=try Posting(id:"abc",business_date:"2024-02-29",entries:[Entry("meal",50),Entry("bank",-50)])
        _=try populated.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                            changes:[Revision(txID:"abc",parent:nil,replacement:tx)]),sync:false)
        XCTAssertTrue(try PostingSearch(category:"spend").results(in:populated).isEmpty)
        XCTAssertEqual(try PostingSearch(category:"spend",descendants:true).results(in:populated).count,1)
        XCTAssertThrowsError(try move("spend","meal"))
        XCTAssertThrowsError(try move("spend","salary"))
        XCTAssertThrowsError(try move("meal","meal"))
        try move("food",nil)
        let restored=try journal.verifiedReplay()
        XCTAssertEqual(restored.preferences.parents,["meal":"food"])
        XCTAssertEqual(restored.preferenceHistory.count,3)
        XCTAssertTrue(restored.ledger.transactions.isEmpty)
    }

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
