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

    func command(in journal: Journal, replacing id: String? = nil) throws -> Mutation {
        let ledger = journal.ledger
        guard let primary = ledger.accounts[account], let secondary = ledger.accounts[counterparty],
              account != counterparty, accepts(primary, primary: true), accepts(secondary, primary: false),
              validDate(date), note.count <= 2048 else { throw FinanceError.invalid }
        let minor = try ledger.currency.parse(amount)
        let incoming = kind == .income || kind == .refund
        var entries = try [Entry(account, incoming ? minor : -minor)]
        if kind == .repayment && !interest.isEmpty {
            let fee = try ledger.currency.parse(interest)
            guard fee < minor, ledger.accounts[interestCategory] == .expense else { throw FinanceError.invalid }
            entries += try [Entry(counterparty, minor - fee), Entry(interestCategory, fee)]
        } else {
            entries.append(try Entry(counterparty, incoming ? -minor : minor))
        }
        if kind == .refund {
            guard let expense = ledger.transactions.first(where: { $0.id == original }),
                  expense.business_date <= date else { throw FinanceError.invalid }
        }
        let tx = Posting(id: id ?? financeID(), business_date: date, entries: entries,
                         original_tx_id: kind == .refund ? original : nil,
                         note: note.isEmpty ? nil : note.precomposedStringWithCanonicalMapping)
        return Mutation(requestID: financeID(), bookID: journal.bookID, currency: ledger.currency,
                        changes: [Revision(txID: tx.id, parent: journal.heads[tx.id], replacement: tx)])
    }
}
