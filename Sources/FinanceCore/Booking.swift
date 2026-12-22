import Foundation

struct Booking: Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case expense = "支出", income = "收入", transfer = "转账", refund = "退款", repayment = "还款"
        var id: String { rawValue }
    }

    var kind = Kind.expense
    var account = ""
    var counterparty = ""
    var amount = ""
    var date = ""
    var note = ""
    var interest = ""
    var interestCategory = ""
    var original = ""
    struct Extra: Identifiable, Sendable {
        let id = financeID()
        var account = ""
        var amount = ""
    }
    var extra: [Extra] = []
    var correction: PostingSearch.Match?
    var labelIDs: [String] = []
    var paymentChannel = ""
    var merchant = ""
    var privateMerchant = ""

    func accepts(_ type: AccountKind, primary: Bool) -> Bool {
        if primary {
            return type == .asset || (type == .liability && (kind == .expense || kind == .refund))
        }
        switch kind {
        case .expense, .refund: return type == .expense
        case .income: return type == .income
        case .transfer: return type == .asset
        case .repayment: return type == .liability
        }
    }

    func command(in journal: Journal) throws -> Mutation {
        let currency = journal.ledger.currency
        var lines = try extra.map { try ManualPosting.Line(account: $0.account, minor: String(currency.parse($0.amount))) }
        var principal = try currency.parse(amount)
        // Earlier forms supplied total repayment inclusive of interest.
        if !interest.isEmpty {
            guard kind == .repayment, extra.isEmpty else { throw FinanceError.invalid }
            let fee = try currency.parse(interest)
            guard fee < principal else { throw FinanceError.invalid }
            principal -= fee
            lines.append(.init(account: interestCategory, minor: String(fee)))
        }
        lines.insert(.init(account: counterparty, minor: String(principal)), at: 0)
        return try ManualPosting(kind: kind, funding: account, date: date, lines: lines, note: note,
                                 original: original,privateMerchant: privateMerchant,labelIDs:labelIDs,paymentChannel:paymentChannel).command(in: journal, replacing: correction)
    }

    static func edit(_ match: PostingSearch.Match, in journal: Journal) throws -> Booking {
        _ = try match.reversal(in: journal)
        let tx = match.posting
        let debits = tx.entries.filter { $0.amount > 0 }
        let credits = tx.entries.filter { $0.amount < 0 }
        let accounts = journal.ledger.accounts
        let incoming = tx.original_tx_id != nil || credits.contains { accounts[$0.account] == .income }
        let funding = incoming ? debits : credits
        let lines = incoming ? credits : debits
        guard funding.count == 1, let first = lines.first, lines.count <= 100,
              !tx.entries.contains(where: { accounts[$0.account] == .equity }) else { throw FinanceError.invalid }
        let kind: Kind
        if incoming { kind = tx.original_tx_id == nil ? .income : .refund }
        else if accounts[first.account] == .asset { kind = .transfer }
        else if accounts[first.account] == .liability { kind = .repayment }
        else { kind = .expense }
        let currency = journal.ledger.currency
        return Booking(kind: kind, account: funding[0].account, counterparty: first.account,
                       amount: currency.display(abs(first.amount)), date: tx.business_date, note: tx.note ?? "",
                       original: tx.original_tx_id ?? "",
                       extra: lines.dropFirst().map { Extra(account: $0.account, amount: currency.display(abs($0.amount))) },
                       correction: match,paymentChannel:tx.paymentChannel ?? "",privateMerchant:tx.privateMerchant ?? "")
    }
}

struct ManualPosting: Sendable {
    struct Line: Sendable {
        let account, minor: String
    }
    let kind: Booking.Kind
    let funding, date: String
    let lines: [Line]
    var note = ""
    var original = ""
    var privateMerchant = ""
    var labelIDs: [String] = []
    var paymentChannel = ""

    func command(in journal: Journal, replacing match: PostingSearch.Match? = nil) throws -> Mutation {
        let ledger = journal.ledger
        let rules = Booking(kind: kind)
        guard let primary = ledger.accounts[funding], rules.accepts(primary, primary: true),
              (1...100).contains(lines.count), validDate(date), note.count <= 2048,
              (kind == .refund) == !original.isEmpty else { throw FinanceError.invalid }
        if let match {
            _ = try match.reversal(in: journal)
            guard !match.posting.entries.contains(where: { ledger.accounts[$0.account] == .equity })
            else { throw FinanceError.denied }
        }
        let id = match?.id ?? financeID()
        let incoming = kind == .income || kind == .refund
        var entries = [Entry]()
        var total: Int64 = 0
        for (index, line) in lines.enumerated() {
            let fee = index > 0 && (kind == .transfer || kind == .repayment)
            guard line.account != funding, let type = ledger.accounts[line.account],
                  fee ? type == .expense : rules.accepts(type, primary: false),
                  let amount = Int64(line.minor), amount > 0, String(amount) == line.minor
            else { throw FinanceError.invalid }
            total = try checked(Decimal(total) + Decimal(amount))
            entries.append(try Entry(line.account, incoming ? -amount : amount))
        }
        entries.insert(try Entry(funding, incoming ? total : -total), at: incoming ? 0 : entries.count)
        if kind == .refund {
            guard original != id, let expense = ledger.transactions.first(where: { $0.id == original }),
                  expense.original_tx_id == nil, expense.business_date <= date else { throw FinanceError.invalid }
        }
        guard !ledger.transactions.contains(where: { $0.original_tx_id == id && $0.business_date < date })
        else { throw FinanceError.invalid }
        let tx = Posting(id: id, business_date: date, entries: entries,
                         original_tx_id: kind == .refund ? original : nil,
                         strong_key: match?.posting.strong_key,
                         note: note.isEmpty ? nil : note.precomposedStringWithCanonicalMapping,
                         privateMerchant:privateMerchant.isEmpty ? nil : privateMerchant,
                         initialLabelIDs:labelIDs.isEmpty ? nil : labelIDs.sorted(),
                         paymentChannel:paymentChannel.isEmpty ? nil : paymentChannel)
        let mutation = Mutation(requestID: financeID(), bookID: journal.bookID, currency: ledger.currency,
                                changes: [Revision(txID: id, parent: match?.versions.last?.id, replacement: tx)])
        var projected = journal
        _ = try projected.apply(mutation, sync: false)
        return mutation
    }
}
