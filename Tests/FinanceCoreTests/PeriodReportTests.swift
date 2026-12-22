#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore
final class PeriodReportTests:XCTestCase,@unchecked Sendable {
    private struct Fixture:Decodable {let currency:Currency;let timezone:String;let accounts:[String:AccountKind];let liquid:Set<String>;let unknown_opening:Set<String>;let transactions:[Posting]}
    private func fixture()throws->(Fixture,[String:Any]) {
        let url=try XCTUnwrap(Bundle.module.url(forResource:"period-report-v1",withExtension:"json"));let data=try Data(contentsOf:url)
        return (try JSONDecoder().decode(Fixture.self,from:data),try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any]))
    }
    func testSharedNaturalPeriodsComparisonAndContributionGolden()throws {
        let (f,json)=try fixture();let ledger=Ledger(currency:f.currency,timezone:f.timezone,accounts:f.accounts,transactions:f.transactions)
        for item in json["cases"] as! [[String:Any]] {
            let report=try PeriodReport.build(ledger,liquid:f.liquid,unknown:f.unknown_opening,kind:PeriodReport.Kind(rawValue:item["kind"] as! String)!,anchor:item["anchor"] as! String)
            XCTAssertEqual(report.bounds.from,item["from"] as? String);XCTAssertEqual(report.bounds.until,item["until"] as? String)
            XCTAssertEqual(report.bounds.previousFrom,item["previous_from"] as? String);XCTAssertEqual(report.bounds.previousUntil,item["previous_until"] as? String)
            for metric in report.metrics {
                if let expected=item[metric] as? String {XCTAssertEqual(report.amount(metric,prior:false).map(String.init),expected)}
                if let expected=item["previous_"+metric] as? String {XCTAssertEqual(report.amount(metric,prior:true).map(String.init),expected)}
            }
            XCTAssertEqual(Set(report.rows.map(\.id)),Set(item["ids"] as! [String]))
            XCTAssertTrue(report.rows.allSatisfy{$0.business_date>=report.bounds.from && $0.business_date<report.bounds.until})
        }
        let unknown=try PeriodReport.build(ledger,liquid:f.liquid,unknown:["bank"],kind:.year,anchor:"2024-02-29")
        XCTAssertNil(unknown.current.netAssets);XCTAssertNil(unknown.opening)
        XCTAssertThrowsError(try PeriodReport.bounds(.week,anchor:"2024-02-30"))
        let first=try PeriodReport.build(ledger,liquid:f.liquid,unknown:[],kind:.month,anchor:"0001-02-01");XCTAssertEqual(first.previousOpening,0)
    }
    func testSyncedSourceUsesCurrentHeadAndRejectsChangedFeedEvidence()async throws {
        struct Sample:Decodable {let book:String;let operations:[EntityStream.Edit]}
        let url=try XCTUnwrap(Bundle.module.url(forResource:"entity-ledger-v1",withExtension:"json"))
        let sample=try JSONDecoder().decode(Sample.self,from:Data(contentsOf:url))
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"card":.liability,"food":.expense,"salary":.income],liquid:["bank"],bookID:sample.book)
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:"sync-period",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true,csvExportEnabled:true)
        let service=FinanceService(isolated:journal,file:FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),session:session,sourceKey:SymmetricKey(size:.bits256),testKey:SymmetricKey(size:.bits256))
        let content=SymmetricKey(size:.bits256)
        let access=ImportSendAccess(session:session,book:sample.book,signingKey:Data(repeating:2,count:32),enabled:true,version:1,keys:["1":content])
        let records=try sample.operations.map{try FinanceRecord.seal(JSONEncoder().encode($0),owner:"42",epoch:"1",version:"1",key:content)}
        let rows=try records.enumerated().map {index,record -> [String:Any] in ["cursor":String(index+1),"deviceId":scope.device,"recordId":record.recordId,"envelope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(record.envelope))]}
        try await service.receivePage(scope:scope,after:"0",data:JSONSerialization.data(withJSONObject:["records":rows,"nextCursor":String(rows.count),"highWater":String(rows.count),"hasMore":false]))
        let report=try await service.preparePeriodReport(kind:.month,anchor:"2024-02-29",access:access)
        XCTAssertEqual(report.report.rows.count,3);XCTAssertEqual(report.report.current.expense,515)
        let pending=try await service.previewPeriodCSV(report,columns:[.metric,.current],maskDates:false,maskAmounts:false)
        let unknown=try FinanceRecord.seal(Data("[\"future-required-event\"]".utf8),owner:"42",epoch:"1",version:"1",key:content)
        let next:[String:Any] = ["cursor":String(rows.count+1),"deviceId":scope.device,"recordId":unknown.recordId,"envelope":try JSONSerialization.jsonObject(with:JSONEncoder().encode(unknown.envelope))]
        try await service.receivePage(scope:scope,after:String(rows.count),data:JSONSerialization.data(withJSONObject:["records":[next],"nextCursor":String(rows.count+1),"highWater":String(rows.count+1),"hasMore":false]))
        let active=await service.periodCurrent(report);XCTAssertFalse(active)
        do {_ = try await service.periodContribution(report,index:0);XCTFail("old synced evidence survived source change")}catch{}
        do {try await service.confirmPeriodCSV(pending,target:.memory{_ in XCTFail("old synced report exported")});XCTFail()}catch{}
    }
    private final class Sink:@unchecked Sendable {let lock=NSLock();var data=Data();func write(_ value:Data){lock.withLock{data=value}};func get()->Data{lock.withLock{data}}}
    func testReadOnlySnapshotCSVPermissionsColumnsMasksAndSourceInvalidation()async throws {
        let (f,_)=try fixture();var journal=Journal(currency:f.currency,timezone:f.timezone,accounts:f.accounts,liquid:f.liquid)
        for row in f.transactions {_ = try journal.apply(.init(requestID:financeID(),bookID:journal.bookID,currency:f.currency,changes:[.init(txID:row.id,parent:nil,replacement:row)]),sync:false)}
        let session=try FinanceSession(scope:.init(owner:"42",device:financeID(),session:"period",epoch:"1",generation:1),foreground:true,unlocked:true,writable:true,csvExportEnabled:true)
        let service=FinanceService(isolated:journal,file:FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),session:session)
        let ticket=try await service.preparePeriodReport(kind:.year,anchor:"2024-02-29")
        let contribution=try await service.periodContribution(ticket,index:0);XCTAssertTrue(contribution.contains("2024-01-01"))
        let csv=try await service.previewPeriodCSV(ticket,columns:[.metric,.current,.previous,.delta,.currency,.range],maskDates:true,maskAmounts:true)
        let sink=Sink();try await service.confirmPeriodCSV(csv,target:.memory{sink.write($0)})
        let text=String(decoding:sink.get(),as:UTF8.self)
        XCTAssertTrue(text.contains("metric"));XCTAssertTrue(text.contains("***"));XCTAssertFalse(text.contains("2024"));XCTAssertFalse(text.contains("1700"))
        do{try await service.confirmPeriodCSV(csv,target:.memory{_ in XCTFail("replayed export")});XCTFail()}catch{}
        let minimal=try await service.previewPeriodCSV(ticket,columns:[.metric,.currency],maskDates:false,maskAmounts:false)
        let minimalSink=Sink();try await service.confirmPeriodCSV(minimal,target:.memory{minimalSink.write($0)})
        XCTAssertEqual(String(decoding:minimalSink.get(),as:UTF8.self).components(separatedBy:"\r\n")[0],"\"metric\",\"currency\"")
        let stale=try await service.previewPeriodCSV(ticket,columns:[.metric,.current],maskDates:false,maskAmounts:false)
        let book=try await service.snapshot();let command=try Booking(account:"bank",counterparty:"food",amount:"1",date:"2024-03-01").command(in:book)
        let change=try await service.prepare(command);_ = try await service.confirmFromNativeView(change)
        let valid=await service.periodCurrent(ticket);XCTAssertFalse(valid)
        do{_ = try await service.periodContribution(ticket,index:0);XCTFail()}catch{}
        do{try await service.confirmPeriodCSV(stale,target:.memory{_ in XCTFail("stale write")});XCTFail()}catch{}
        let current=try await service.preparePeriodReport(kind:.week,anchor:"2025-01-01")
        let pending=try await service.previewPeriodCSV(current,columns:[.metric,.current],maskDates:false,maskAmounts:false)
        do {_ = try await service.previewPeriodCSV(ticket,columns:[.metric],maskDates:false,maskAmounts:false);XCTFail("old snapshot revived")}catch{}
        let freshSink=Sink();try await service.confirmPeriodCSV(pending,target:.memory{freshSink.write($0)})
        XCTAssertFalse(freshSink.get().isEmpty,"late old preview must not cancel the new export")
        let revokedExport=try await service.previewPeriodCSV(current,columns:[.metric,.current],maskDates:false,maskAmounts:false)
        session.revoke()
        do{try await service.confirmPeriodCSV(revokedExport,target:.memory{_ in XCTFail("revoked write")});XCTFail()}catch{}
        let disabled=try FinanceSession(scope:.init(owner:"42",device:financeID(),session:"readonly",epoch:"1",generation:1),foreground:true,unlocked:true,writable:false)
        let reader=FinanceService(isolated:journal,file:FileManager.default.temporaryDirectory.appendingPathComponent(financeID()),session:disabled)
        let report=try await reader.preparePeriodReport(kind:.month,anchor:"2024-02-29")
        do{_ = try await reader.previewPeriodCSV(report,columns:[.metric],maskDates:false,maskAmounts:false);XCTFail()}catch{}
        await reader.cancelPeriodReport(report);let cancelled=await reader.periodCurrent(report);XCTAssertFalse(cancelled)
    }
}
#endif
