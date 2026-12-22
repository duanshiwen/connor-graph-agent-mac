import Foundation

struct JournalCSV: Decodable, Equatable, Sendable {
    enum Column: String, Decodable, CaseIterable, Sendable {
        case merchant, note, paymentChannel = "payment_channel"
        case date = "business_date", id = "transaction_id", account, debit = "debit_minor", credit = "credit_minor", currency, category, amount = "amount_minor"
    }
    enum Mode: String, Decodable, Sendable { case masked, full }
    var from = "", until = ""
    var columns:[Column] = [.date,.id,.account,.debit,.credit,.currency]
    var mode = Mode.masked

    final class Ticket: @unchecked Sendable {
        let options: JournalCSV
        let rows: Int
        let book: String
        let revision: Int
        let expires: ContinuousClock.Instant
        private let mutex = NSLock()
        private var valid = true

        func invalidate() { mutex.withLock { valid = false } }

        func consume() throws {
            try mutex.withLock {
                guard valid else { throw FinanceError.stale }
                valid = false
            }
        }

        init(options: JournalCSV, rows: Int, book: String, revision: Int, expires: ContinuousClock.Instant) {
            self.options = options
            self.rows = rows
            self.book = book
            self.revision = revision
            self.expires = expires
        }
    }

    private func identifier(_ value: String) throws -> String {
        if mode == .masked { return "***" }
        guard let first = value.unicodeScalars.first, let last = value.unicodeScalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace,
              !"=+-@＝＋－＠".unicodeScalars.contains(first),
              value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 })
        else { throw FinanceError.invalid }
        return value
    }

    private func privateField(_ value:String?) throws -> String {
        if mode == .masked { return "***" }
        guard let value,!value.isEmpty else { return "" }
        return try identifier(value)
    }

    func generate(in journal: Journal) throws -> (rows: Int, bytes: Data) {
        guard !columns.isEmpty, Set(columns).count == columns.count else { throw FinanceError.invalid }
        let ledger = journal.ledger
        _ = try ledger.statement(from: from, until: until, liquid: journal.liquid, unknown: journal.unknown)
        var output = Data()
        func append(_ fields: [String]) {
            let row = fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
            output.append(contentsOf: (row + "\r\n").utf8)
        }
        append(columns.map(\.rawValue))
        var seen = Set<String>(), rows = 0
        let postings = ledger.transactions.filter { $0.business_date >= from && $0.business_date < until }.sorted {
            $0.business_date == $1.business_date ? $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) :
                $0.business_date < $1.business_date
        }
        for tx in postings where seen.insert(tx.id).inserted {
            let id = try identifier(tx.id)
            for entry in tx.entries {
                let account = try identifier(entry.account)
                try append(columns.map { column in
                    switch column {
                    case .date: mode == .masked ? String(tx.business_date.prefix(7)) : tx.business_date
                    case .id: id
                    case .account: account
                    case .amount: String(entry.amount)
                    case .category: mode == .masked ? "***" : (ledger.accounts[entry.account] == .expense || ledger.accounts[entry.account] == .income ? account : "")
                    case .debit: entry.amount > 0 ? String(entry.amount) : ""
                    case .credit: entry.amount < 0 ? String(entry.amount.magnitude) : ""
                    case .merchant: try privateField(tx.privateMerchant)
                    case .note: try privateField(tx.note)
                    case .paymentChannel: try privateField(tx.paymentChannel)
                    case .currency: ledger.currency.rawValue
                    }
                })
                rows += 1
            }
        }
        return (rows, output)
    }
}
