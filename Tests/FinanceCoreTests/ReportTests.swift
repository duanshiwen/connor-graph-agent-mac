#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ReportTests: XCTestCase, @unchecked Sendable {
    func testRepriceDollarPortfolioAfterClosure() throws {
        var journal=Journal(currency:.USD,timezone:"Asia/Shanghai",accounts:["bank":.asset,"broker":.asset,"gain":.income],liquid:["bank"])
        var parent:String?
        func trade(_ date:String,_ kind:Trade.Kind?,_ units:String,_ gross:String,_ fee:String) throws {
            let id=financeID()
            let event=kind.map { Trade(id:id,date:date,kind:$0,units:units,gross:gross,fee:fee) }
            let revision=Investment(key:.init(account:"broker",instrument:"synthetic",currency:.USD),scale:0,cash:"bank",income:"gain",
                trade:event,quote:kind==nil ? .init(date:date,source:"test",minor:1200):nil,parent:parent)
            let command=try journal.investmentMutation(revision,request:id)
            parent=try journal.apply(command,sync:false)
        }
        func save(_ report:MonthReport) throws {
            let command=Mutation(requestID:report.id,bookID:journal.bookID,currency:.USD,changes:[],report:report)
            _=try journal.apply(command,sync:false)
        }
        try trade("2024-02-28",.buy,"10","10000","200")
        try trade("2024-02-29",.sell,"4","4800","100")
        try trade("2024-02-29",.dividend,"0","300","0")
        var rates=[ExchangeQuote(from:.USD,to:.CNY,date:"2024-02-28",rate:"7.20",source:"test"),
                   ExchangeQuote(from:.USD,to:.CNY,date:"2024-02-29",rate:"7.30",source:"test")]
        let input=MonthReport.Inputs(month:"2024-02",display:.CNY,dailyRates:rates)
        XCTAssertNil(try journal.monthReport(input).translatedClosing)
        try trade("2024-02-29",nil,"0","0","0")
        let feb=try journal.monthReport(input)
        XCTAssertEqual(feb.translation?.closing,14600)
        XCTAssertEqual(feb.translation?.income,6716)
        XCTAssertEqual(feb.translation?.valuation,7884)
        try save(feb)
        try trade("2024-03-01",.sell,"6","7200","100")
        rates.append(.init(from:.USD,to:.CNY,date:"2024-03-01",rate:"7.40",source:"test"))
        XCTAssertNil(try journal.monthReport(.init(month:"2024-03",display:.CNY,dailyRates:rates)).translatedClosing)
        rates[2].confirmedPrior=true
        let march=try journal.monthReport(.init(month:"2024-03",display:.CNY,dailyRates:rates))
        XCTAssertEqual(march.translation?.closing,14060)
        XCTAssertEqual(march.translation?.income,7252)
        XCTAssertEqual(march.translation?.valuation,-7992)
        XCTAssertEqual(march.translation?.difference,200)
        try save(march)
        let yen=ExchangeQuote(from:.USD,to:.JPY,date:"2024-02-28",rate:"150",source:"test",confirmedPrior:true)
        let revised=try journal.monthReport(feb.repriced(in:journal,display:.JPY,rates:[yen]))
        XCTAssertEqual(revised.translation?.closing,3000)
        try save(revised)
        let restored=try JSONDecoder().decode(Journal.self,from:JSONEncoder().encode(journal)).verifiedReplay()
        XCTAssertEqual(restored.history[feb.id]?.command.report,feb)
        XCTAssertEqual(restored.history[revised.id]?.command.report?.inputs.previous,feb.id)
        XCTAssertEqual(restored.reports.count,3)
    }

    func testImportedQuotesRequireExactPairAndSeparateCarryConsent() throws {
        let row = "2024-02-28,USD,CNY,7.20,手录"
        func read(_ text: String, prior: Bool = false) throws -> ExchangeQuote {
            let quotes = try ReportRateInput.parse(ReportRateInput.header + "\n" + text,
                base: .USD, display: .CNY, prior: prior, requireHeader: true)
            guard let first = quotes.first else { throw FinanceError.invalid }
            return first
        }
        XCTAssertNil(try read(row).convert(10000, through: "2024-02-29"))
        XCTAssertEqual(try read(row, prior: true).convert(10000, through: "2024-02-29"), 72000)
        for bad in [row + "\n" + row, row + ",true", row.replacingOccurrences(of: "USD", with: "JPY"),
                    row.replacingOccurrences(of: "手录", with: "=1+1"), row.replacingOccurrences(of: "7.20", with: "7e1")] {
            XCTAssertThrowsError(try read(bad))
        }
    }

    func testInvestmentTranslationAcrossLiquidation() async throws {
        struct Sample: Decodable {
            let base,display:Currency
            let rates,events:[[String]]
            let opening,price:[String]
            let february,march:[String:Int64]
        }
        let url=try XCTUnwrap(Bundle.module.url(forResource:"portfolio-fx-v1",withExtension:"json"))
        let f=try JSONDecoder().decode(Sample.self,from:Data(contentsOf:url))
        var j=Journal(currency:f.base,timezone:"Asia/Shanghai",accounts:["bank":.asset,"broker":.asset,"gain":.income,"opening":.equity],liquid:["bank"])
        let amount=try XCTUnwrap(Int64(f.opening[1]))
        let row=try Posting(id:financeID(),business_date:f.opening[0],entries:[Entry("bank",amount),Entry("opening",-amount)])
        _=try j.apply(.init(requestID:financeID(),bookID:j.bookID,currency:f.base,changes:[.init(txID:row.id,parent:nil,replacement:row)]),sync:false)
        var parent:String?
        func save(_ event:[String]?,price:Holding.Price?=nil) throws {
            let id=financeID()
            let trade=try event.map { Trade(id:id,date:$0[0],kind:try XCTUnwrap(Trade.Kind(rawValue:$0[1])),units:$0[2],gross:$0[3],fee:$0[4]) }
            let change=Investment(key:.init(account:"broker",instrument:"synthetic",currency:f.base),scale:0,cash:"bank",income:"gain",trade:trade,quote:price,parent:parent)
            let cmd=try j.investmentMutation(change,request:id)
            parent=try j.apply(cmd,sync:false)
        }
        let rates=f.rates.map { ExchangeQuote(from:f.base,to:f.display,date:$0[0],rate:$0[1],source:"fixture") }
        func check(_ report:MonthReport,_ values:[String:Int64]) throws {
            let pos=try XCTUnwrap(report.portfolio.values.first)
            XCTAssertEqual(report.statement.balances["bank"],values["cash"])
            XCTAssertEqual(pos.cost,values["cost"])
            XCTAssertEqual(pos.realized,values["realized"])
            XCTAssertEqual(pos.dividends,values["dividends"])
            XCTAssertEqual(pos.market,values["market"])
            XCTAssertEqual(report.portfolio.valuedNet,values["baseNet"])
            XCTAssertEqual(report.translation?.opening,values["opening"])
            XCTAssertEqual(report.translation?.bookChange,values["book"])
            XCTAssertEqual(report.translation?.valuation,values["valuation"])
            XCTAssertEqual(report.translation?.closing,values["closing"])
            XCTAssertEqual(report.translation?.difference,values["fx"])
        }
        for event in f.events.prefix(3) { try save(event) }
        let feb=MonthReport.Inputs(month:"2024-02",display:f.display,dailyRates:Array(rates.prefix(5)))
        let missing=try j.monthReport(feb)
        XCTAssertNil(missing.translatedClosing)
        try save(nil,price:.init(date:f.price[0],source:"fixture",minor:try XCTUnwrap(Int64(f.price[1]))))
        let frozen=try j.monthReport(missing.inputsForRecalculation(in:j))
        try check(frozen,f.february)
        _=try j.apply(.init(requestID:frozen.id,bookID:j.bookID,currency:f.base,changes:[],report:frozen),sync:false)
        var gap=feb
        gap.dailyRates?.remove(at:2)
        let partial=try j.monthReport(gap)
        XCTAssertNil(partial.translation?.bookChange)
        XCTAssertNil(partial.translation?.difference)
        XCTAssertEqual(partial.translatedClosing,162720)
        gap.dailyRates?.removeLast()
        XCTAssertNil(try j.monthReport(gap).translatedClosing)
        try save(f.events[3])
        let march=try j.monthReport(.init(month:"2024-03",display:f.display,dailyRates:rates))
        try check(march,f.march)
        let replay=try JSONDecoder().decode(Journal.self,from:JSONEncoder().encode(j)).verifiedReplay()
        XCTAssertEqual(replay.reports.first,frozen)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:file) }
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let service=FinanceService(isolated:replay,file:file,session:session,testKey:SymmetricKey(size:.bits256))
        let revision=replay.history.count
        let ticket=try await service.authorizeFXFromNativeView(frozen,revision:revision)
        let answer=try await service.oneTimeFXAnswer(ticket)
        XCTAssertTrue(answer.contains("40.77"))
        XCTAssertTrue(answer.contains(frozen.id))
        do { _ = try await service.oneTimeFXAnswer(ticket); XCTFail() } catch FinanceError.denied {}
        do { _ = try await service.authorizeFXFromNativeView(march,revision:revision); XCTFail() } catch FinanceError.stale {}
        for metric in MonthReport.FXMetric.allCases {
            let selection=try await service.authorizeFXFromNativeView(frozen,revision:revision,metric:metric)
            let response=try await service.oneTimeFXAnswer(selection)
            XCTAssertTrue(response.contains(metric.rawValue))
            XCTAssertTrue(response.contains(frozen.id))
        }
        XCTAssertNil(partial.explain(.book))
        XCTAssertNotNil(partial.explain(.closing))
        let cancelled=try await service.authorizeFXFromNativeView(frozen,revision:revision)
        await service.cancel()
        do { _ = try await service.oneTimeFXAnswer(cancelled); XCTFail() } catch FinanceError.denied {}
        let revoked=try await service.authorizeFXFromNativeView(frozen,revision:revision)
        await service.lock()
        do { _ = try await service.oneTimeFXAnswer(revoked); XCTFail() } catch {}
        XCTAssertNil(missing.translatedClosing)
    }

    func testTranslateEachAccountAndBusinessDayLine() async throws {
        struct Sample: Decodable {
            let base, display: Currency
            let month: String
            let accounts: [String:AccountKind]
            let transactions: [Posting]
            let rates: [[String]]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "month-fx-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        var journal = Journal(currency: f.base, timezone: "Asia/Shanghai", accounts: f.accounts, liquid: ["bank","cash"])
        let entries = f.transactions.map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: f.base, changes: entries), sync: false)
        let rates = f.rates.map { ExchangeQuote(from: f.base, to: f.display, date: $0[0], rate: $0[1], source: "fixture") }
        var input = MonthReport.Inputs(month: f.month, display: f.display, dailyRates: rates)
        let saved = try journal.monthReport(input)
        XCTAssertEqual(saved.translation, .init(income: 12, expense: 0, opening: 72000, closing: 75016,
                                               bookChange: 12, valuation: 0, difference: 3004))
        input.dailyRates = [rates[0],rates[2]]
        let gap = try journal.monthReport(input)
        XCTAssertNil(gap.translation?.income)
        XCTAssertNil(gap.translation?.difference)
        XCTAssertEqual(gap.translatedClosing, 75016)
        input.dailyRates = [rates[0],rates[1]]
        XCTAssertNil(try journal.monthReport(input).translatedClosing)
        input.dailyRates = nil
        input.closingRate = rates[2]
        XCTAssertEqual(try journal.monthReport(input).translatedClosing, 75015)
        XCTAssertEqual(saved.translatedClosing, 75016)
        _=try journal.apply(.init(requestID:saved.id,bookID:journal.bookID,currency:f.base,changes:[],report:saved),sync:false)
        var repricedBook=journal
        let yen=rates.map { ExchangeQuote(from:f.base,to:.JPY,date:$0.date,rate:"150",source:"fixture") }
        let revised=try repricedBook.monthReport(saved.repriced(in:repricedBook,display:.JPY,rates:yen))
        XCTAssertEqual(revised.inputs.previous,saved.id)
        XCTAssertNotNil(revised.translatedClosing)
        _=try repricedBook.apply(.init(requestID:revised.id,bookID:journal.bookID,currency:f.base,changes:[],report:revised),sync:false)
        let replay=try repricedBook.verifiedReplay()
        XCTAssertEqual(replay.history[saved.id]?.command.report,saved)
        XCTAssertEqual(replay.history[revised.id]?.command.report,revised)
        var local=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"salary":.income],liquid:["bank"])
        let cash=try Posting(id:"local",business_date:"2024-02-02",entries:[Entry("bank",1000),Entry("salary",-1000)])
        _=try local.apply(.init(requestID:financeID(),bookID:local.bookID,currency:.CNY,
                                changes:[Revision(txID:cash.id,parent:nil,replacement:cash)]),sync:false)
        let other=try local.monthReport(.init(month:f.month,display:.CNY))
        _=try local.apply(.init(requestID:other.id,bookID:local.bookID,currency:.CNY,changes:[],report:other),sync:false)
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        func service(_ book:Journal)->FinanceService {
            FinanceService(isolated:book,file:FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),session:session)
        }
        let a=service(journal),b=service(local)
        let ga=try await a.authorizeSummaryFromNativeView(scope:scope,book:journal.bookID)
        let gb=try await b.authorizeSummaryFromNativeView(scope:scope,book:local.bookID)
        let bank=UUID()
        func reader(_ id:UUID) throws -> ConsolidatedRead {
            try ConsolidatedRead(books:[.init(service:a,grant:ga,alias:"usd",version:saved.id,verifiedAccounts:["bank":bank,"cash":UUID()]),
                .init(service:b,grant:gb,alias:"cny",version:other.id,verifiedAccounts:["bank":id])],
                from:"2024-02-01",until:"2024-03-01",currency:.CNY)
        }
        let raw=Data(#"{"tool":"finance.report","arguments":{"book_ids":["usd","cny"],"kind":"assets","period":{"from":"2024-02-01","to_exclusive":"2024-03-01"},"report_currency":"CNY"}}"#.utf8)
        let denied=try await reader(bank).request(raw)
        XCTAssertEqual(denied.status,"DENIED")
        let good=try reader(UUID())
        let card=await good.request(raw)
        let report=try await good.review(XCTUnwrap(card.card_ref))
        XCTAssertTrue(report.lines.contains("合并估值净资产 76016"))
        XCTAssertTrue(report.lines.contains("合并收入 1012"))
        let held=try reader(UUID())
        let ticket=await held.request(raw)
        let ref=try XCTUnwrap(ticket.card_ref)
        await b.revokeSummaryAccess()
        do { _=try await held.review(ref);XCTFail() } catch {}
    }

    func testFrozenEvidenceAndRecalculation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["broker": .asset, "bank": .asset, "food": .expense, "opening": .equity],
                        liquid: ["bank"])
        let opening = try Posting(id: "base", business_date: "2024-01-01",
                                  entries: [Entry("broker",6120),Entry("bank",95880),Entry("opening",-102000)])
        let meal = try Posting(id: "meal", business_date: "2024-02-29",
                               entries: [Entry("food",2000),Entry("bank",-2000)])
        let head = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                        changes: [opening,meal].map { Revision(txID: $0.id, parent: nil, replacement: $0) }),
                               sync: false)
        let service = FinanceService(isolated: j, file: file, session: session, testKey: key)
        let sample = try HoldingSample.load()
        let holding = try sample.holding(price: .init(date: "2024-02-29", source: "fixture", minor: 1200),
                                         events: Array(sample.events.prefix(3)))
        let rate = ExchangeQuote(from: .CNY, to: .USD, date: "2024-02-29", rate: "0.14", source: "fixture")
        var inputs = MonthReport.Inputs(month: "2024-02", display: .USD, holdings: [holding], closingRate: rate)
        let preview = try await service.prepareMonthReport(inputs)
        let original = try XCTUnwrap(preview.command.report)
        XCTAssertEqual(original.statement.netAssets, 100000)
        XCTAssertEqual(original.portfolio.valuedNet, 101080)
        XCTAssertEqual(original.translatedClosing, 14151)
        XCTAssertEqual(original.evidence.count, 2)
        XCTAssertTrue(original.gaps.contains("缺少汇率 · 2024-01-31"))
        XCTAssertNil(original.translation?.difference)
        _ = try await service.confirmFromNativeView(preview)
        let changed = try Posting(id: "meal", business_date: "2024-03-01", entries: meal.entries)
        let correction = Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                  changes: [Revision(txID: "meal", parent: head, replacement: changed)])
        let draft = try await service.prepare(correction)
        _ = try await service.confirmFromNativeView(draft)
        inputs.previous = original.id
        inputs.closingRate = nil
        let recalc = try await service.prepareMonthReport(inputs)
        let revised = try XCTUnwrap(recalc.command.report)
        XCTAssertEqual(try revised.changes(since: original), ["meal"])
        XCTAssertEqual(revised.statement.expense, 0)
        XCTAssertNil(revised.translatedClosing)
        XCTAssertTrue(revised.gaps.contains("缺少期末汇率"))
        _ = try await service.confirmFromNativeView(recalc)
        await service.lock()
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let reopened = try JSONDecoder().decode(Journal.self, from: raw)
        XCTAssertEqual(reopened.reports.count, 2)
        XCTAssertEqual(reopened.history[original.id]?.command.report, original)
        XCTAssertEqual(reopened.history[revised.id]?.command.report, revised)
        XCTAssertEqual(try reopened.summary().expense, 2000)
        XCTAssertTrue(reopened.pendingSeal.isEmpty)
    }
}
#endif
