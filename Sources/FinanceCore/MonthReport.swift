import Foundation

struct MonthReport: Codable, Equatable, Identifiable, Sendable {
    struct Inputs: Codable, Equatable, Sendable {
        let month: String
        let display: Currency
        var holdings: [Holding] = []
        var closingRate: ExchangeQuote?
        var previous: String?
        // Missing on historical reports calculated with aggregate closing conversion.
        var dailyRates: [ExchangeQuote]?
    }

    struct Evidence: Codable, Equatable, Sendable {
        let operation: String
        let posting: Posting
    }

    let id, bookID, from, until, rulesVersion, timezone: String
    let currency: Currency
    let inputs: Inputs
    let accounts: [String: AccountKind]
    let liquid: Set<String>
    let evidence: [Evidence]
    let statement: Statement
    let portfolio: Portfolio
    let translatedClosing: Int64?
    let gaps: [String]
    struct Translation: Codable, Equatable, Sendable {
        let income, expense, opening, closing, bookChange, valuation, difference: Int64?
    }
    var translation: Translation?

    enum FXMetric: String, CaseIterable, Sendable {
        case difference = "折算差额", income = "折算收入", expense = "折算净消费", opening = "折算期初"
        case closing = "折算期末", book = "账面变动", valuation = "估值变动"
    }

    func explain(_ metric:FXMetric) -> String? {
        guard currency != inputs.display, let fx = translation else { return nil }
        let value:Int64?, basis:String
        switch metric {
        case .difference: return fxExplanation
        case .income: value = fx.income; basis = "收入分录按业务日汇率逐行折算。"
        case .expense: value = fx.expense; basis = "费用和退款按各自业务日逐行折算。"
        case .opening: value = fx.opening; basis = "上月末余额和持仓按上月末汇率逐项折算。"
        case .closing: value = fx.closing; basis = "月末余额中以市值替换持仓成本，再按月末汇率逐项折算。"
        case .book: value = fx.bookChange; basis = "资产和负债分录按发生日汇率逐行折算。"
        case .valuation: value = fx.valuation; basis = "各持仓期末与期初未实现损益之差按月末汇率逐项折算。"
        }
        guard let value else { return nil }
        return "\(inputs.month) · \(id) · \(inputs.display.rawValue)\n\(metric.rawValue) \(inputs.display.display(value))\n" +
            basis + " 请查看本版汇率、持仓和流水依据。"
    }

    var fxExplanation: String? {
        guard currency != inputs.display, let fx = translation, let net = fx.closing, let start = fx.opening,
              let book = fx.bookChange, let gain = fx.valuation, let difference = fx.difference else { return nil }
        let unit = inputs.display
        return "\(inputs.month) · \(id) · \(unit.rawValue)\n折算差额 \(unit.display(difference))"
            + "\n期末 \(unit.display(net)) − 期初 \(unit.display(start)) − 账面变动 (\(unit.display(book))) − 估值变动 (\(unit.display(gain)))。"
            + "\n账面变动按发生日逐行折算。请在本版查看汇率、持仓和流水依据。"
    }

    func inputsForRecalculation(in journal: Journal) -> Inputs {
        var next = inputs
        if journal.investments.contains(where: { ($0.trade?.date ?? until) < until }) {
            next.holdings = []
        }
        return next
    }

    func repriced(in journal:Journal,display:Currency,rates:[ExchangeQuote]) throws -> Inputs {
        guard journal.history[id]?.command.report==self,bookID==journal.bookID else { throw FinanceError.stale }
        let current=inputsForRecalculation(in:journal)
        return Inputs(month:inputs.month,display:display,holdings:current.holdings,previous:id,dailyRates:rates)
    }

    func changes(since old: MonthReport) throws -> [String] {
        guard old.bookID == bookID, old.from == from, old.until == until else { throw FinanceError.invalid }
        let prior = Dictionary(uniqueKeysWithValues: old.evidence.map { ($0.posting.id, $0.operation) })
        let current = Dictionary(uniqueKeysWithValues: evidence.map { ($0.posting.id, $0.operation) })
        return Set(prior.keys).union(current.keys).filter { prior[$0] != current[$0] }.sorted()
    }
}

extension Journal {
    var reports: [MonthReport] {
        history.values.filter { $0.command.report != nil }.sorted { ($0.time, $0.id) > ($1.time, $1.id) }
            .compactMap { $0.command.report }
    }

    func monthReport(_ inputs: MonthReport.Inputs, id: String = financeID()) throws -> MonthReport {
        let start = inputs.month + "-01"
        guard validDate(start), let year = Int(inputs.month.prefix(4)), let month = Int(inputs.month.suffix(2)),
              !id.isEmpty else { throw FinanceError.invalid }
        let end = String(format: "%04d-%02d-01", year + month / 12, month % 12 + 1)
        let through = try FinanceAnalysis.dueDate(year: year, month: month, anchor: 31)
        if let prior = inputs.previous {
            guard let old = history[prior]?.command.report, old.from == start, old.bookID == bookID else {
                throw FinanceError.stale
            }
        }
        let statement = try ledger.statement(from: start, until: end, liquid: liquid, unknown: unknown)
        let evidence = try ledger.transactions.filter { $0.business_date < end }
            .sorted { ($0.business_date, $0.id) < ($1.business_date, $1.id) }
            .map { tx -> MonthReport.Evidence in
                guard let head = heads[tx.id] else { throw FinanceError.stale }
                return MonthReport.Evidence(operation: head, posting: tx)
            }
        var gaps = unknown.map { "期初未知 · " + $0 }
        let reconciled = Set(history.values.compactMap { $0.command.reconciliation }
            .filter { $0.through == through && $0.matches(self) }.map(\.account))
        for (account, kind) in ledger.accounts where kind == .asset || kind == .liability {
            if !reconciled.contains(account) { gaps.append("月末未核对 · " + account) }
        }
        var inputs = inputs
        let recorded = investedHoldings(through: through)
        if !recorded.isEmpty {
            guard inputs.holdings.isEmpty || inputs.holdings == recorded else { throw FinanceError.stale }
            inputs.holdings = recorded
            for (account, group) in Dictionary(grouping: recorded, by: { $0.key.account }) {
                var total = Decimal.zero
                for holding in group { total += Decimal(try holding.project(through: through).cost) }
                guard try checked(total) == statement.balances[account] else { throw FinanceError.stale }
            }
        }
        for h in inputs.holdings {
            guard ledger.accounts[h.key.account] == .asset, h.events.allSatisfy({ $0.date <= through }) else {
                throw FinanceError.invalid
            }
        }
        let portfolio = try Portfolio(holdings: inputs.holdings, through: through, currency: ledger.currency,
                                      bookNet: statement.netAssets)
        for key in portfolio.missingPrices { gaps.append("缺少报价 · " + key.account + " · " + key.instrument) }
        let closing: Int64?
        var translation: MonthReport.Translation?
        if let rates = inputs.dailyRates {
            translation = try lineTranslation(inputs: inputs, rates: rates, start: start, through: through,
                                              statement: statement, portfolio: portfolio, gaps: &gaps)
            closing = translation?.closing
        } else if inputs.display == ledger.currency {
            guard inputs.closingRate == nil else { throw FinanceError.invalid }
            closing = portfolio.valuedNet
        } else {
            if let rate = inputs.closingRate {
                guard rate.from == ledger.currency, rate.to == inputs.display else { throw FinanceError.invalid }
                let converted = try rate.convert(portfolio.valuedNet ?? 0, through: through)
                closing = portfolio.valuedNet == nil ? nil : converted
                if converted == nil { gaps.append("缺少期末汇率") }
            } else {
                gaps.append("缺少期末汇率")
                closing = nil
            }
        }
        return MonthReport(id: id, bookID: bookID, from: start, until: end, rulesVersion: translation == nil ? "1" : "2",
                           timezone: ledger.timezone, currency: ledger.currency, inputs: inputs,
                           accounts: ledger.accounts, liquid: liquid, evidence: evidence, statement: statement,
                           portfolio: portfolio, translatedClosing: closing, gaps: Set(gaps).sorted(), translation: translation)
    }
}
