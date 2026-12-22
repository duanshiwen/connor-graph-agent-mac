#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class BookingIntentTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable { let valid: String; let invalid: [String] }
    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }
    private let clock = Clock()
    private let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["bank": .asset, "food": .expense, "salary": .income, "fees": .expense, "cash": .asset], liquid: ["bank"])
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
    private let aliases = BookingIntent.Aliases(book: "b1", revision: "r17", funding: ["bank1": "bank"],
                                                categories: ["food": "food", "salary": "salary"])

    func testBookingLabelAliasesAreExplicitAndUnique() throws {
        let raw=try sample().valid.replacingOccurrences(of:#""kind":"#,with:#""tag_ids":["one","two"],"kind":"#)
        var grant=aliases
        let a=financeID(),b=financeID()
        XCTAssertThrowsError(try BookingIntent(Data(raw.utf8),aliases:grant,currency:.CNY))
        grant.tags=["one":a,"two":b]
        XCTAssertEqual(try BookingIntent(Data(raw.utf8),aliases:grant,currency:.CNY).manual?.labelIDs,[a,b])
        for value in ["one",a,"ungranted"] {
            let bad=raw.replacingOccurrences(of:"two",with:value)
            XCTAssertThrowsError(try BookingIntent(Data(bad.utf8),aliases:grant,currency:.CNY))
        }
    }

    func testPrivateBookingTextRequiresSeparateGrants() async throws {
        defer { try? FileManager.default.removeItem(at:file) }
        let raw=try sample().valid.replacingOccurrences(of:#""kind":"#,with:#""merchant":"甲乙","note":"本地文字","kind":"#)
        let data=Data(raw.utf8)
        var scopeAliases=aliases
        for (merchant,note) in [(false,true),(true,false)] {
            scopeAliases.allowMerchant=merchant
            scopeAliases.allowNote=note
            XCTAssertThrowsError(try BookingIntent(data,aliases:scopeAliases,currency:.CNY))
        }
        scopeAliases.allowMerchant=true
        scopeAliases.allowNote=true
        XCTAssertThrowsError(try BookingIntent(Data(raw.replacingOccurrences(of:"甲乙",with:"").utf8),aliases:scopeAliases,currency:.CNY))
        let service=try open()
        let access=try await service.authorizeBookingFromNativeView(scope:scope,book:journal.bookID,revision:0,aliases:scopeAliases)
        let status=await service.requestBooking(data,scope:scope,grant:access)
        XCTAssertFalse(String(decoding:try JSONEncoder().encode(status),as:UTF8.self).contains("本地文字"))
        let id=try XCTUnwrap(status.card_ref)
        let card=try await service.bookingForNativeView(id,scope:scope,grant:access)
        XCTAssertEqual(card.posting.privateMerchant,"甲乙")
        XCTAssertEqual(card.posting.note,"本地文字")
        try await service.confirmBookingFromNativeView(id,scope:scope,grant:access)
        let state=try await service.snapshot()
        XCTAssertEqual(state.ledger.transactions.first?.note,"本地文字")
    }

    private func sample() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "booking-intent-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func open(_ enabled: Bool = true) throws -> FinanceService {
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true, bookingDraftEnabled: enabled)
        return FinanceService(isolated: journal, file: file, session: session, now: { self.clock.now() })
    }

    private func grant(_ service: FinanceService) async throws -> FinanceService.BookingGrant {
        try await service.authorizeBookingFromNativeView(scope: scope, book: journal.bookID, revision: 0, aliases: aliases)
    }

    private func request(_ service: FinanceService, _ access: FinanceService.BookingGrant) async throws -> String {
        let status = try await service.requestBooking(Data(sample().valid.utf8), scope: scope, grant: access)
        let bytes = try JSONEncoder().encode(status)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        let ref = try XCTUnwrap(status.card_ref)
        XCTAssertNotNil(UUID(uuidString: ref))
        XCTAssertEqual(result, ["action": "finance.prepare", "status": "READY", "card_ref": ref])
        return ref
    }

    func testSplitRefundAndTransfer() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        struct Cases: Decodable { let split, transfer, refund: String; let invalid: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "booking-actions-v1", withExtension: "json"))
        let samples = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
        let service = try open()
        func authorize(_ revision: Int, _ originals: [String: String]) async throws -> FinanceService.BookingGrant {
            let names = BookingIntent.Aliases(book: "b1", revision: "r17",
                funding: ["bank1": "bank", "samebank": "bank", "cash1": "cash"],
                categories: ["food": "food", "foodcopy": "food", "fees": "fees"], originals: originals)
            return try await service.authorizeBookingFromNativeView(scope: scope, book: journal.bookID,
                                                                    revision: revision, aliases: names)
        }
        func confirm(_ text: String, _ access: FinanceService.BookingGrant, _ expected: String? = nil) async throws -> String {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: access)
            let ref = try XCTUnwrap(status.card_ref)
            let card = try await service.bookingForNativeView(ref, scope: scope, grant: access)
            XCTAssertEqual(card.posting.original_tx_id, expected)
            try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)
            do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() }
            catch FinanceError.denied {}
            return card.posting.id
        }
        let first = try await authorize(0, [:])
        let source = try await confirm(samples.split, first)
        let second = try await authorize(1, ["original1": source])
        XCTAssertEqual(samples.invalid.count, 16)
        for text in samples.invalid {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: second)
            XCTAssertNil(status.card_ref, text)
        }
        let saved = try await service.snapshot()
        XCTAssertEqual(try saved.summary().expense, 3800)
        _ = try await confirm(samples.refund, second, source)
        let third = try await authorize(2, ["original1": source])
        let repeated = await service.requestBooking(Data(samples.refund.utf8), scope: scope, grant: third)
        XCTAssertNil(repeated.card_ref)
        _ = try await confirm(samples.transfer, third)
        let final = try await service.snapshot()
        XCTAssertEqual(final.history.count, 3)
        XCTAssertEqual(try final.summary().expense, 0)
        XCTAssertEqual(try final.summary().income, 0)
        XCTAssertEqual(try final.summary().balances["cash"], 3800)
        XCTAssertEqual(try final.summary().balances["bank"], -3800)
    }

    func testStrictInputsAndIndependentConfirmation() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let f = try sample()
        XCTAssertEqual(f.invalid.count, 17)
        let service = try open()
        let access = try await grant(service)
        let extras = [f.valid + "{}", f.valid.replacingOccurrences(of: "\"wechat\"", with: "null"),
                      f.valid.replacingOccurrences(of: "wechat", with: "bad/id"),
                      f.valid.replacingOccurrences(of: "\"kind\":", with: #""k\u0069nd":"income","kind":"#)]
        for text in f.invalid + extras {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: access)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(status)), ["status": "DENIED"])
        }
        let ref = try await request(service, access)
        let card = try await service.bookingForNativeView(ref, scope: scope, grant: access)
        XCTAssertEqual(card.channel, "wechat")
        XCTAssertNil(card.posting.strong_key)
        XCTAssertEqual(card.posting.entries, try [Entry("food", 3800), Entry("bank", -3800)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let foreign = try await grant(open())
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: foreign); XCTFail() } catch FinanceError.denied {}
        try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() } catch FinanceError.denied {}
        let saved = try await service.snapshot()
        XCTAssertEqual(saved.history.count, 1)
        XCTAssertEqual(try saved.summary().expense, 3800)
        XCTAssertEqual(saved.ledger.transactions, [card.posting])
    }

    func testCancelExpiryRevocationAndVersionBinding() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        do { _ = try await grant(open(false)); XCTFail() } catch FinanceError.denied {}
        let service = try open()
        let first = try await grant(service)
        let cancelled = try await request(service, first)
        await service.cancelBookingFromNativeView(cancelled, grant: first)
        do { try await service.confirmBookingFromNativeView(cancelled, scope: scope, grant: first); XCTFail() } catch FinanceError.denied {}
        let next = try await grant(service)
        let expired = try await request(service, next)
        clock.expire()
        do { try await service.confirmBookingFromNativeView(expired, scope: scope, grant: next); XCTFail() } catch FinanceError.denied {}
        let revised = try await grant(service)
        let stale = try await request(service, revised)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let change = try Booking(account: "bank", counterparty: "food", amount: "1", date: "2026-12-15").command(in: journal)
        let preview = try await service.prepare(change)
        _ = try await service.confirmFromNativeView(preview)
        do { try await service.confirmBookingFromNativeView(stale, scope: scope, grant: revised); XCTFail() } catch FinanceError.denied {}
        do { _ = try await grant(service); XCTFail() } catch FinanceError.denied {}
        let second = try open()
        let secondGrant = try await grant(second)
        let locked = try await request(second, secondGrant)
        second.session.revoke()
        do { try await second.confirmBookingFromNativeView(locked, scope: scope, grant: secondGrant); XCTFail() } catch FinanceError.locked {}
    }

    func testReviewRequiredAndAliasBounds() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let service = try open()
        let old = try await grant(service)
        let previous = try await request(service, old)
        let access = try await grant(service)
        let ref = try await request(service, access)
        await service.cancelBookingFromNativeView(previous, grant: old)
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() }
        catch FinanceError.denied {}
        _ = try await service.bookingForNativeView(ref, scope: scope, grant: access)
        try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)

        let names = (0...100).map { String(repeating:"a",count:125) + String(format:"%03d",$0) }
        let aliases = BookingIntent.Aliases(book:"b1",revision:"r17",funding:["bank1":"bank"],
            categories:Dictionary(uniqueKeysWithValues:names.enumerated().map { ($0.element,"food"+String($0.offset)) }))
        func bytes(_ count:Int) throws -> Data {
            let fields:[String:Any] = ["business_date":"2026-12-13","account_id":"bank1","amount_minor":String(count),
                "currency":"CNY","kind":"expense","splits":names.prefix(count).map { ["category_id":$0,"amount_minor":"1"] }]
            return try JSONSerialization.data(withJSONObject:["tool":"finance.prepare","arguments":
                ["book_id":"b1","action":"create","expected_revision":"r17","fields":fields]])
        }
        var raw = try bytes(100)
        raw.append(Data(repeating:32,count:32768-raw.count))
        XCTAssertEqual(try BookingIntent(raw, aliases:aliases, currency:.CNY).manual?.lines.count,100)
        raw.append(32)
        XCTAssertThrowsError(try BookingIntent(raw, aliases:aliases, currency:.CNY))
        XCTAssertThrowsError(try BookingIntent(bytes(101), aliases:aliases, currency:.CNY))
    }

    func testSeparateEditGrantAndReversal() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        struct Edit: Decodable { let correct, reverse: String; let invalid: [String] }
        struct Create: Decodable { let split: String }
        func fixture<T:Decodable>(_ name:String) throws -> T {
            let url=try XCTUnwrap(Bundle.module.url(forResource:name,withExtension:"json"))
            return try JSONDecoder().decode(T.self,from:Data(contentsOf:url))
        }
        let edits:Edit=try fixture("booking-edits-v1")
        let create:Create=try fixture("booking-actions-v1")
        let service=try open()
        func authorize(_ n:Int,_ match:PostingSearch.Match?=nil) async throws -> FinanceService.BookingGrant {
            let names=BookingIntent.Aliases(book:"b1",revision:"r17",funding:["bank1":"bank"],
                categories:["food":"food","fees":"fees"],originals:match.map { ["original1":$0.id] } ?? [:],
                editable:match.map { ["edit1":$0] } ?? [:])
            return try await service.authorizeBookingFromNativeView(scope:scope,book:journal.bookID,revision:n,aliases:names)
        }
        func preview(_ text:String,_ grant:FinanceService.BookingGrant) async throws -> (String,FinanceService.NativeBooking) {
            let status=await service.requestBooking(Data(text.utf8),scope:scope,grant:grant)
            let ref=try XCTUnwrap(status.card_ref)
            return (ref,try await service.bookingForNativeView(ref,scope:scope,grant:grant))
        }
        let start=try await authorize(0)
        let (id,first)=try await preview(create.split,start)
        try await service.confirmBookingFromNativeView(id,scope:scope,grant:start)
        func active() async throws -> PostingSearch.Match {
            let journal=try await service.snapshot()
            return try XCTUnwrap(PostingSearch().results(in:journal).first)
        }
        let original=try await active()
        let second=try await authorize(1,original)
        XCTAssertEqual(edits.invalid.count,16)
        for raw in edits.invalid {
            let status=await service.requestBooking(Data(raw.utf8),scope:scope,grant:second)
            XCTAssertNil(status.card_ref,raw)
        }
        let (undo,_)=try await preview(edits.reverse,second)
        await service.cancelBookingFromNativeView(undo,grant:second)
        let edit=try await authorize(1,original)
        let (ref,change)=try await preview(edits.correct,edit)
        XCTAssertEqual(change.before,first.posting)
        XCTAssertEqual(change.posting.id,original.id)
        XCTAssertFalse(change.reversal)
        try await service.confirmBookingFromNativeView(ref,scope:scope,grant:edit)
        let revised=try await active()
        XCTAssertEqual(revised.debit,3500)
        let stale=try await authorize(2,original)
        let denied=await service.requestBooking(Data(edits.reverse.utf8),scope:scope,grant:stale)
        XCTAssertNil(denied.card_ref)
        let third=try await authorize(2,revised)
        let (reverse,card)=try await preview(edits.reverse,third)
        XCTAssertTrue(card.reversal)
        XCTAssertEqual(card.before,change.posting)
        try await service.confirmBookingFromNativeView(reverse,scope:scope,grant:third)
        let closed=try await active()
        XCTAssertTrue(closed.revoked)
        XCTAssertEqual(closed.versions.count,3)
        let closedBook=try await service.snapshot()
        XCTAssertEqual(try closedBook.summary().expense,0)
    }

    func testReconcileOnlyAfterNativeReview() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        struct Cases:Decodable { let match, prior, difference:String; let invalid:[String] }
        let url=try XCTUnwrap(Bundle.module.url(forResource:"booking-reconcile-v1",withExtension:"json"))
        let cases=try JSONDecoder().decode(Cases.self,from:Data(contentsOf:url))
        let service=try open()
        let initial=try await grant(service)
        let ref=try await request(service,initial)
        _=try await service.bookingForNativeView(ref,scope:scope,grant:initial)
        try await service.confirmBookingFromNativeView(ref,scope:scope,grant:initial)
        func authorize(_ n:Int) async throws -> FinanceService.BookingGrant {
            var names=aliases
            names.checks=["check1":"bank"]
            return try await service.authorizeBookingFromNativeView(scope:scope,book:journal.bookID,revision:n,aliases:names)
        }
        func inspect(_ text:String,_ access:FinanceService.BookingGrant) async throws -> (String,FinanceService.StatementReview) {
            let status=await service.requestBooking(Data(text.utf8),scope:scope,grant:access)
            let reference=try XCTUnwrap(status.card_ref)
            do { try await service.confirmBookingFromNativeView(reference,scope:scope,grant:access); XCTFail() }
            catch FinanceError.denied {}
            let details=try await service.statementForNativeView(reference,scope:scope,grant:access)
            return (reference,try XCTUnwrap(details))
        }
        let second=try await authorize(1)
        XCTAssertEqual(cases.invalid.count,16)
        for text in cases.invalid {
            let status=await service.requestBooking(Data(text.utf8),scope:scope,grant:second)
            XCTAssertNil(status.card_ref)
        }
        for value in ["-3900",String(Int64.max)] {
            let grant=try await authorize(1)
            let text=cases.difference.replacingOccurrences(of:"-3900",with:value)
            let (id,card)=try await inspect(text,grant)
            XCTAssertFalse(card.canConfirm)
            XCTAssertEqual(card.difference,Decimal(Int64(value)!)+3800)
            do { try await service.confirmBookingFromNativeView(id,scope:scope,grant:grant);XCTFail() }
            catch FinanceError.denied {}
            await service.cancelBookingFromNativeView(id,grant:grant)
        }
        for (index,raw) in [cases.prior,cases.match].enumerated() {
            let grant=try await authorize(index+1)
            let (id,card)=try await inspect(raw,grant)
            XCTAssertTrue(card.canConfirm)
            try await service.confirmBookingFromNativeView(id,scope:scope,grant:grant)
        }
        let duplicate=try await authorize(3)
        let (id,card)=try await inspect(cases.match,duplicate)
        XCTAssertFalse(card.canConfirm)
        await service.cancelBookingFromNativeView(id,grant:duplicate)
        let saved=try await service.snapshot()
        XCTAssertEqual(saved.history.count,3)
        let checks=saved.history.values.compactMap { $0.command.reconciliation }
        XCTAssertEqual(checks.count,2)
        let active=try XCTUnwrap(PostingSearch().results(in:saved).first)
        let edit=try ManualPosting(kind:.expense,funding:"bank",date:"2026-12-13",
                                   lines:[.init(account:"food",minor:"3500")]).command(in:saved,replacing:active)
        let preview=try await service.prepare(edit)
        _=try await service.confirmFromNativeView(preview)
        let revised=try await service.snapshot()
        XCTAssertEqual(checks.filter { $0.matches(revised) }.map { $0.through },["2026-12-12"])
    }

    func testWatchPermissionPreservesHistoricalQuote() throws {
        var state=journal
        let id=financeID()
        let item=WatchSnapshot(id:id,instrument:"TEST",market:"SYN",currency:.CNY,watch:false,note:"旧笔记",
                               quotes:[.init(date:"2026-12-01",price_minor:"1100",source:"手工")])
        let initial=try Mutation(requestID:financeID(),bookID:state.bookID,currency:.CNY,changes:[],
                                 observation:WatchRevision(snapshot:item,parent:nil))
        _=try state.apply(initial,sync:false)
        let first=try XCTUnwrap(state.currentWatch(id)?.id)
        let raw=#"{"tool":"finance.portfolio.prepare","arguments":{"account_id":"p1","instrument_id":"i1","action":"watch","fields":{}}}"#
        func draft(_ action:String,_ parent:String,_ fields:String="{}") throws -> PortfolioIntent {
            let text=raw.replacingOccurrences(of:"watch",with:action).replacingOccurrences(of:"{}",with:fields)
            let permission=PortfolioPermission(accountAlias:"p1",instrumentAlias:"i1",action:action,account:"cash",
                instrument:"TEST",cash:"bank",income:"salary",scale:2,watch:.init(id:id,market:"SYN",parent:parent))
            return try PortfolioIntent(Data(text.utf8),permission:permission,journal:state)
        }
        let one=try draft("watch",first)
        _=try state.apply(one.mutation,sync:false)
        let next=try XCTUnwrap(state.currentWatch(id)?.id)
        let note=#"{"note":"仅供复核"}"#
        XCTAssertThrowsError(try draft("note",first,note))
        XCTAssertThrowsError(try draft("note",next,note.replacingOccurrences(of:"仅供复核",with:String(repeating:"测",count:513))))
        let two=try draft("note",next,note)
        _=try state.apply(two.mutation,sync:false)
        let three=try draft("unwatch",XCTUnwrap(state.currentWatch(id)?.id))
        _=try state.apply(three.mutation,sync:false)
        let end=try XCTUnwrap(state.currentWatch(id)?.command.observation?.snapshot)
        XCTAssertFalse(end.watch)
        XCTAssertEqual(end.note,"仅供复核")
        XCTAssertEqual(end.quotes,item.quotes)
        XCTAssertTrue(state.ledger.transactions.isEmpty)
    }

    func testPortfolioGrantChecksAmountsAndPrivateReview() async throws {
        defer { try? FileManager.default.removeItem(at:file) }
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true,investmentDraftEnabled:true)
        let service=FinanceService(isolated:journal,file:file,session:session,now:{self.clock.now()})
        func authorize(_ action:String,_ count:Int) async throws -> FinanceService.BookingGrant {
            let permission=PortfolioPermission(accountAlias:"p1",instrumentAlias:"i1",action:action,account:"cash",
                instrument:"synthetic",cash:"bank",income:"salary",scale:2)
            return try await service.authorizeInvestmentFromNativeView(scope:scope,book:journal.bookID,revision:count,permission:permission)
        }
        let raw=#"{"tool":"finance.portfolio.prepare","arguments":{"account_id":"p1","instrument_id":"i1","action":"buy","fields":{"business_date":"2026-12-01","currency":"CNY","units_decimal":"2.5","price":"10","fee_minor":"10"}}}"#
        let first=try await authorize("buy",0)
        for invalid in ["0","-1","01","2.501","2e1","9999999999999999999","1\",\"price\":\"2"] {
            let data=Data(raw.replacingOccurrences(of:"2.5",with:invalid).utf8)
            let status=await service.requestBooking(data,scope:scope,grant:first)
            XCTAssertNil(status.card_ref)
        }
        func accept(_ text:String,_ access:FinanceService.BookingGrant) async throws {
            let status=await service.requestBooking(Data(text.utf8),scope:scope,grant:access)
            XCTAssertEqual(status.action,"finance.portfolio.prepare")
            let ref=try XCTUnwrap(status.card_ref)
            do { try await service.confirmBookingFromNativeView(ref,scope:scope,grant:access);XCTFail() } catch FinanceError.denied {}
            let detail=try await service.planForNativeView(ref,scope:scope,grant:access)
            XCTAssertTrue(detail?.contains("不下单")==true)
            try await service.confirmBookingFromNativeView(ref,scope:scope,grant:access)
        }
        try await accept(raw,first)
        let sell=raw.replacingOccurrences(of:"buy",with:"sell").replacingOccurrences(of:"12-01",with:"12-02")
            .replacingOccurrences(of:"2.5",with:"1").replacingOccurrences(of:"\"price\":\"10\"",with:"\"price\":\"12\"")
            .replacingOccurrences(of:"fee_minor\":\"10",with:"fee_minor\":\"5")
        try await accept(sell,authorize("sell",1))
        let dividend=#"{"tool":"finance.portfolio.prepare","arguments":{"account_id":"p1","instrument_id":"i1","action":"dividend","fields":{"business_date":"2026-12-03","currency":"CNY","amount_minor":"100"}}}"#
        try await accept(dividend,authorize("dividend",2))
        let quote=#"{"tool":"finance.portfolio.prepare","arguments":{"account_id":"p1","instrument_id":"i1","action":"quote","fields":{"business_date":"2026-12-04","currency":"CNY","price":"11.00"}}}"#
        try await accept(quote,authorize("quote",3))
        let saved=try await service.snapshot()
        let value=try XCTUnwrap(saved.investedHoldings(through:"2026-12-04").first).project(through:"2026-12-04")
        XCTAssertEqual(value.units,150)
        XCTAssertEqual(value.cost,1506)
        XCTAssertEqual(value.realized,191)
        XCTAssertEqual(value.dividends,100)
        XCTAssertEqual(value.market,1650)
    }

    func testPlanScopeDoesNotAuthorizePayments() async throws {
        defer { try? FileManager.default.removeItem(at:file) }
        struct Plans:Decodable { let budget,total,schedule,once:String;let invalid:[String] }
        let url=try XCTUnwrap(Bundle.module.url(forResource:"plan-intent-v1",withExtension:"json"))
        let plans=try JSONDecoder().decode(Plans.self,from:Data(contentsOf:url))
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true,planDraftEnabled:true)
        let service=FinanceService(isolated:journal,file:file,session:session,now:{ self.clock.now() })
        do { _=try await grant(service);XCTFail() } catch FinanceError.denied {}
        let permissions=PlanAuthority(budgets:true,expense:"food",through:"2027-03-31",device:scope.device)
        func authorize(_ n:Int,_ plans:PlanAuthority) async throws -> FinanceService.BookingGrant {
            try await service.authorizePlanFromNativeView(scope:scope,book:journal.bookID,revision:n,aliases:aliases,plans:plans)
        }
        func requestPlan(_ text:String,_ grant:FinanceService.BookingGrant) async throws -> String {
            let status=await service.requestBooking(Data(text.utf8),scope:scope,grant:grant)
            XCTAssertEqual(status.action,"finance.plan.prepare")
            let ref=try XCTUnwrap(status.card_ref)
            do { try await service.confirmBookingFromNativeView(ref,scope:scope,grant:grant);XCTFail() }
            catch FinanceError.denied {}
            let details=try await service.planForNativeView(ref,scope:scope,grant:grant)
            try await service.confirmBookingFromNativeView(ref,scope:scope,grant:grant)
            return try XCTUnwrap(details)
        }
        let restricted=try await authorize(0,PlanAuthority(budgets:true))
        let noSchedule=await service.requestBooking(Data(plans.schedule.utf8),scope:scope,grant:restricted)
        XCTAssertNil(noSchedule.card_ref)
        let first=try await authorize(0,permissions)
        XCTAssertEqual(plans.invalid.count,18)
        for raw in plans.invalid + [try sample().valid] {
            let denied=await service.requestBooking(Data(raw.utf8),scope:scope,grant:first)
            XCTAssertNil(denied.card_ref)
        }
        let budget=try await requestPlan(plans.budget,first)
        XCTAssertTrue(budget.contains("80%"))
        let second=try await authorize(1,permissions)
        let duplicate=await service.requestBooking(Data(plans.budget.utf8),scope:scope,grant:second)
        XCTAssertNil(duplicate.card_ref)
        _=try await requestPlan(plans.total,second)
        let third=try await authorize(2,permissions)
        let detail=try await requestPlan(plans.schedule,third)
        XCTAssertTrue(detail.contains("2027-02-28"))
        XCTAssertTrue(detail.contains("2027-03-31"))
        let fourth=try await authorize(3,permissions)
        _=try await requestPlan(plans.once,fourth)
        let snapshot=try await service.snapshot()
        XCTAssertEqual(snapshot.history.count,4)
        XCTAssertEqual(snapshot.budgetRequests?.count,2)
        XCTAssertEqual(snapshot.scheduleRequests?.count,2)
        XCTAssertTrue(snapshot.ledger.transactions.isEmpty)
        let samplePlan=try XCTUnwrap(snapshot.history.values.compactMap { $0.command.schedule?.schedule.plan }.first)
        var weekly=samplePlan
        weekly.recurrence="weekly"
        XCTAssertEqual(try weekly.dates().count,9)
        let yearly=MonthlyPlan(id:"annual",version:"1",anchor:"2024-02-29",through:"2028-03-01",
            currency:.CNY,minor:7,funding:"bank",target:"food",reminderDevice:scope.device,leadDays:0,recurrence:"yearly")
        XCTAssertEqual(try yearly.dates().last,"2028-02-29")
    }

    func testIncomeWithoutChannel() async throws {
        let service = try open()
        let access = try await grant(service)
        let input = try sample().valid.replacingOccurrences(of: "expense", with: "income")
            .replacingOccurrences(of: "food", with: "salary").replacingOccurrences(of: #","channel":"wechat""#, with: "")
        let status = await service.requestBooking(Data(input.utf8), scope: scope, grant: access)
        let card = try await service.bookingForNativeView(XCTUnwrap(status.card_ref), scope: scope, grant: access)
        XCTAssertNil(card.channel)
        XCTAssertEqual(card.posting.entries, try [Entry("bank", 3800), Entry("salary", -3800)])
    }
}
#endif
