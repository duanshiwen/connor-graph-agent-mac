import XCTest
import CryptoKit
@testable import FinanceCore

final class InvestmentTests: XCTestCase {
    private let key = HoldingKey(account: "broker", instrument: "synthetic", currency: .CNY)
    private var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["broker": .asset, "cash": .asset, "gain": .income], liquid: ["cash"])
    private var parent: String?

    private func add(_ trade: Trade?, price: Holding.Price? = nil) throws {
        let item = Investment(key: key, scale: 0, cash: "cash", income: "gain", trade: trade,
                              quote: price, parent: parent)
        let command = try journal.investmentMutation(item, request: trade?.id ?? financeID())
        var forged = command
        forged.bankEvidence = []
        XCTAssertThrowsError(try journal.apply(forged, sync: false))
        XCTAssertThrowsError(try journal.apply(command, sync: true))
        parent = try journal.apply(command, sync: false)
        let retry = try journal.apply(command, sync: false)
        XCTAssertEqual(retry, parent)
        journal = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(journal)).verifiedReplay()
    }

    func testPairedTransferAndReversal() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let key=SymmetricKey(size:.bits256)
        let book=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"cash":.asset,"food":.expense],liquid:["bank","cash"])
        let service=FinanceService(isolated:book,file:root.appendingPathComponent("ledger"),session:session,sourceKey:key)
        func statement(_ fields:String)->Data {
            Data((StatementCSV.Wallet.bank.header.joined(separator:",")+"\n2024-02-28 15:00:00,"+fields+",CNY,内部转账,bank,,成功\n").utf8)
        }
        let debit=statement("a,支出,18.00"),credit=statement("b,收入,18.00")
        let a=try await service.prepareOriginal(debit)
        try await service.confirmOriginal(a.id)
        let b=try await service.prepareOriginal(credit)
        try await service.confirmOriginal(b.id)
        let cmd=try await service.bankTransfer(a.id,from:"bank",left:"x",incoming:b.id,to:"cash",right:"y")
        let pair=try XCTUnwrap(cmd.bankPair)
        let wrong=try StatementCSV.transferSide(statement("b,收入,17.00"),original:b.id,account:"cash",source:"y",debit:false,secret:key)
        XCTAssertThrowsError(try book.transferCommand(BankPair(pair.debit,wrong),request:financeID()))
        XCTAssertThrowsError(try StatementCSV.transferSide(debit,original:a.id,account:"cash",source:"x",debit:false,secret:key))
        XCTAssertThrowsError(try pair.credit.verify(SymmetricKey(size:.bits256)))
        let draft=try await service.prepare(cmd)
        _=try await service.confirmFromNativeView(draft)
        var saved=try await service.snapshot().verifiedReplay()
        let stat=try saved.summary()
        XCTAssertEqual(stat.balances["bank"],-1800)
        XCTAssertEqual(stat.balances["cash"],1800)
        XCTAssertEqual([stat.income,stat.expense,stat.knownAssets,stat.cashFlow],[0,0,0,0])
        let backup=try AppleBackup(scope:scope,journal:saved,sourceKey:key)
        XCTAssertEqual(try backup.inspect(scope:scope).missingDocuments,[a.id,b.id].sorted())
        let mismatched=try AppleBackup(scope:scope,journal:saved,sourceKey:SymmetricKey(size:.bits256))
        XCTAssertThrowsError(try mismatched.inspect(scope:scope))
        try saved.verifyFillDocuments([a.id:debit,b.id:credit])
        XCTAssertThrowsError(try saved.verifyFillDocuments([a.id:credit]))
        XCTAssertThrowsError(try saved.transferCommand(pair,request:financeID()))
        let undo=try saved.transferCommand(pair,request:financeID(),undo:cmd.requestID)
        var bypass=undo
        bypass.bankPair=nil
        XCTAssertThrowsError(try saved.apply(bypass,sync:false))
        let reversal=try await service.prepare(undo)
        _=try await service.confirmFromNativeView(reversal)
        let final=try await service.snapshot().verifiedReplay()
        XCTAssertTrue(final.activeBankPairs.isEmpty)
        XCTAssertTrue(final.ledger.transactions.isEmpty)
        XCTAssertEqual(final.history.count,2)
        _=try final.transferCommand(pair,request:financeID())
    }

    func testOriginalTradeApproval() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let service=FinanceService(isolated:journal,file:root.appendingPathComponent("ledger"),session:session,testKey:SymmetricKey(size:.bits256))
        let buy="B,A,2024-02-28,synthetic,CNY,buy,0,10,10000,200,,"
        let sell="B,S,2024-02-29,synthetic,CNY,sell,0,4,4800,100,,"
        let price="B,Q,2024-02-29,synthetic,CNY,quote,0,0,0,0,1300,"
        let data=Data(([FillSource.header,buy,sell,price].joined(separator:"\r\n")+"\r\n").utf8)
        let file=try await service.prepareOriginal(data)
        try await service.confirmOriginal(file.id)
        for bad in [buy+"\n"+buy,buy.replacingOccurrences(of:"CNY",with:"USD"),buy.replacingOccurrences(of:"10000",with:"010000")] {
            XCTAssertThrowsError(try FillSource.command(Data((FillSource.header+"\n"+bad).utf8),original:file.id,line:2,
                journal:journal,account:"broker",cash:"cash",income:"gain",request:financeID()))
        }
        for line in 2...4 {
            let command=try await service.selectedTrade(file.id,line:line,account:"broker",cash:"cash",income:"gain")
            let preview=try await service.prepare(command)
            _=try await service.confirmFromNativeView(preview)
        }
        let state=try await service.snapshot()
        let restored=try BackupSummary(journal:state.verifiedReplay(),sourceAvailable:false,epoch:"1",olderEpoch:false)
        XCTAssertEqual(restored.missingDocuments,[file.id])
        try state.verifyFillDocuments([file.id:data])
        XCTAssertThrowsError(try state.verifyFillDocuments([file.id:Data("substitute".utf8)]))
        XCTAssertEqual(restored.positions.first?.realized,620)
        do {
            _=try await service.selectedTrade(file.id,line:4,account:"broker",cash:"cash",income:"gain")
            XCTFail()
        } catch FinanceError.invalid {}
    }

    func testCycle() throws {
        struct Cycle: Decodable { let events: [Trade]; let cost, realized: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "portfolio-cycle-v1", withExtension: "json"))
        let cycle = try JSONDecoder().decode(Cycle.self, from: Data(contentsOf: url))
        for (index, event) in cycle.events.enumerated() {
            try add(event)
            let statement = try journal.summary()
            XCTAssertEqual(statement.balances["broker"], Int64(cycle.cost[index]))
            XCTAssertEqual(statement.income, Int64(cycle.realized[index]))
            XCTAssertEqual(statement.expense, 0)
        }
        XCTAssertEqual(try journal.summary().cashFlow, 16)
        let recovery = try BackupSummary(journal: journal.verifiedReplay(), sourceAvailable: false, epoch: "1", olderEpoch: false)
        XCTAssertEqual(recovery.timeline.map(\.action), ["买入", "买入", "卖出", "卖出", "卖出"])
        XCTAssertEqual(recovery.positions.first?.realized, 16)
        XCTAssertFalse(recovery.costMismatch)
        let edit = Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                            changes: [.init(txID: "r1", parent: journal.heads["r1"], replacement: nil)])
        XCTAssertThrowsError(try journal.apply(edit, sync: false))
    }

    func testMonthAndOversell() throws {
        let events = try HoldingSample.load().events
        XCTAssertThrowsError(try add(events[1]))
        for event in events.prefix(3) { try add(event) }
        let inputs = MonthReport.Inputs(month: "2024-02", display: .CNY)
        XCTAssertNil(try journal.monthReport(inputs).translatedClosing)
        try add(nil, price: .init(date: "2024-02-29", source: "manual", minor: 1200))
        try add(events[3])
        let report = try journal.monthReport(inputs)
        XCTAssertEqual(report.translatedClosing, 2000)
        XCTAssertEqual(report.portfolio.values.first?.dividends, 300)
        XCTAssertEqual(report.portfolio.values.first?.realized, 620)
        XCTAssertEqual(try journal.summary().income, 1900)
        XCTAssertEqual(try journal.summary().expense, 0)
    }
}
