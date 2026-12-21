import Foundation

actor ConsolidatedRead {
    struct Source:Sendable {
        let service:FinanceService
        let grant:FinanceService.SummaryGrant
        let alias,version:String
        let verifiedAccounts:[String:UUID]
    }
    struct Status:Encodable,Sendable {
        let status:String
        var action:String?
        var card_ref:String?
    }
    private let books:[Source]
    private let from,until:String
    private let currency:Currency
    private let expires=ContinuousClock.now.advanced(by:.seconds(300))
    private var used=false
    private var ref:String?
    private var revoked=false

    init(books:[Source],from:String,until:String,currency:Currency) throws {
        guard (2...100).contains(books.count),Set(books.map(\.alias)).count==books.count,
              books.allSatisfy({ BookingIntent.validID($0.alias) }),validDate(from),validDate(until),from<until else { throw FinanceError.invalid }
        self.books=books
        self.from=from
        self.until=until
        self.currency=currency
    }

    func revoke() { revoked=true;ref=nil }

    private func verify() throws {
        guard !revoked,!Task.isCancelled,ContinuousClock.now<expires else { throw FinanceError.stale }
        for book in books {
            let s=book.service.session
            guard s.scope==books[0].service.session.scope else { throw FinanceError.denied }
            try s.authorized {}
        }
    }

    private func reports() async throws -> [MonthReport] {
        try verify()
        var ids=Set<String>(),accounts=Set<UUID>(),reports=[MonthReport]()
        for book in books {
            let report=try await book.service.selectedReport(book.version,grant:book.grant)
            let required=Set(report.accounts.filter { $0.value == .asset || $0.value == .liability }.keys)
            guard report.from==from,report.until==until,report.inputs.display==currency,ids.insert(report.bookID).inserted,
                  !required.isEmpty,Set(book.verifiedAccounts.keys)==required else { throw FinanceError.invalid }
            for id in book.verifiedAccounts.values {
                guard id.uuidString != "00000000-0000-0000-0000-000000000000",accounts.insert(id).inserted else { throw FinanceError.invalid }
            }
            reports.append(report)
        }
        for book in books { try await book.service.checkMonthGrant(book.grant) }
        try verify()
        return reports
    }

    func request(_ raw:Data) async -> Status {
        guard !used else { return Status(status:"DENIED") }
        used=true
        do {
            try PostingDigests.checkStringObject(raw)
            guard let root=try JSONSerialization.jsonObject(with:raw) as? [String:Any],
                  Set(root.keys)==["tool","arguments"],root["tool"] as? String=="finance.report",
                  let args=root["arguments"] as? [String:Any],Set(args.keys)==["kind","book_ids","period","report_currency"],
                  args["kind"] as? String=="assets",args["book_ids"] as? [String]==books.map(\.alias),
                  args["period"] as? [String:String]==["from":from,"to_exclusive":until],
                  args["report_currency"] as? String==currency.rawValue else { throw FinanceError.invalid }
            _=try await reports()
            try verify()
            ref=financeID()
            return Status(status:"READY",action:"finance.report",card_ref:ref)
        } catch { return Status(status:"DENIED") }
    }

    func review(_ id:String) async throws -> NativeRead.Result {
        guard id==ref else { throw FinanceError.denied }
        ref=nil
        let values=try await reports()
        var lines=["\(from) 至 \(until) 前 · \(currency.rawValue) 最小单位"]
        for (index,report) in values.enumerated() {
            let original=report.statement.netAssets.map(String.init) ?? "待核对"
            lines.append("\(books[index].alias) · \(report.id) · \(report.currency.rawValue) 原币账面 \(original)")
        }
        func total(_ metric:(MonthReport)->Int64?) -> String {
            let result=values.compactMap(metric)
            guard result.count==values.count else { return "资料不全，暂停合并" }
            return String(describing:result.reduce(Decimal.zero) { $0+Decimal($1) })
        }
        lines.append("合并估值净资产 "+total { $0.translatedClosing })
        lines.append("合并收入 "+total { $0.currency==currency ? $0.statement.income:$0.translation?.income })
        lines.append("合并费用 "+total { $0.currency==currency ? $0.statement.expense:$0.translation?.expense })
        try verify()
        return .init(lines:lines)
    }
}
