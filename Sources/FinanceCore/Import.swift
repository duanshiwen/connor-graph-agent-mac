import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// UTF-8 CSV. A quote is legal only at the start of a field, or as a doubled quote.
enum StatementCSV {
    struct Mapping: Sendable {
        let date, amount, debit, credit: String
    }
    struct Preview: Sendable {
        let fileHash: String
        let command: Mutation
        let duplicates: [Int]
        let invalid: [Int]
        let review: [Int]
        var total: Int { command.changes.count + duplicates.count + invalid.count + review.count }
    }

    static func rows(_ bytes: Data) throws -> [[String]] {
        guard bytes.count <= 16 * 1024 * 1024,
              var input = String(data: bytes, encoding: .utf8), !input.contains("\0") else {
            throw FinanceError.invalid
        }
        if input.first == "\u{feff}" { input.removeFirst() }
        enum State { case start, data, quoted, closed }
        var state = State.start, rows = [[String]](), row = [String](), value = ""
        func flush(_ newline: Bool) throws {
            guard row.count < 128, rows.count <= 100_000, value.utf8.count <= 65_536 else {
                throw FinanceError.invalid
            }
            row.append(value)
            value = ""
            if newline { rows.append(row); row = [] }
            state = .start
        }
        for c in input {
            if c == "\"" {
                switch state {
                case .start: state = .quoted
                case .quoted: state = .closed
                case .closed: value.append(c); state = .quoted
                case .data: throw FinanceError.invalid
                }
            } else if state == .quoted {
                value.append(c)
            } else if c == "," || c == "\n" || c == "\r\n" || c == "\r" {
                try flush(c != ",")
            } else {
                guard state != .closed else { throw FinanceError.invalid }
                value.append(c)
                state = .data
            }
        }
        guard state != .quoted else { throw FinanceError.invalid }
        if !row.isEmpty || state != .start { try flush(true) }
        return rows
    }

    private static func isFormula(_ value: String) -> Bool {
        guard let first = value.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.first else {
            return false
        }
        return "=+-@".unicodeScalars.contains(first)
    }

    #if canImport(CryptoKit)
    // One key per book, independent of the local database and transport keys.
    static func preview(_ bytes: Data, mapping: Mapping, journal: Journal, sourceKey: SymmetricKey) throws -> Preview {
        guard sourceKey.bitCount == 256 else { throw FinanceError.invalid }
        let table = try rows(bytes)
        guard let header = table.first, Set(header).count == header.count,
              let date = header.firstIndex(of: mapping.date),
              let amount = header.firstIndex(of: mapping.amount),
              let debit = header.firstIndex(of: mapping.debit),
              let credit = header.firstIndex(of: mapping.credit) else { throw FinanceError.invalid }
        guard Set([date, amount, debit, credit]).count == 4 else { throw FinanceError.invalid }
        let fileHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var accepted = [Revision](), invalid = [Int](), duplicates = [Int](), review = [Int]()
        var known = [String: Posting]()
        for t in journal.ledger.transactions {
            if let key = t.strong_key { known[key] = t }
        }
        for (index, row) in table.enumerated().dropFirst() {
            let line = index + 1
            guard row.count == header.count, validDate(row[date]),
                  let n = try? journal.ledger.currency.parse(row[amount]),
                  row[debit] != row[credit], let d = journal.ledger.accounts[row[debit]],
                  let c = journal.ledger.accounts[row[credit]],
                  d != .income, c != .expense, !row.contains(where: isFormula)
            else { invalid.append(line); continue }
            let identity = Data("file:v1:\(fileHash):\(line)".utf8)
            let key = HMAC<SHA256>.authenticationCode(for: identity, using: sourceKey)
                .map { String(format: "%02x", $0) }.joined()
            let t = try Posting(id: financeID(), business_date: row[date],
                                entries: [Entry(row[debit], n), Entry(row[credit], -n)], strong_key: key)
            if let old = known[key] {
                if old.entries == t.entries && old.business_date == t.business_date {
                    duplicates.append(line)
                } else { review.append(line) }
            } else if t.entries.contains(where: {
                journal.archived.contains($0.account) || t.business_date < (journal.openingDates[$0.account] ?? "0001-01-01")
            }) { review.append(line) }
            else {
                known[key] = t
                accepted.append(Revision(txID: t.id, parent: nil, replacement: t))
            }
        }
        let mutation = Mutation(requestID: financeID(), bookID: journal.bookID, currency: journal.ledger.currency, changes: accepted)
        return Preview(fileHash: fileHash, command: mutation, duplicates: duplicates, invalid: invalid, review: review)
    }

    #endif

    static func export(_ rows: [[String]]) -> Data {
        let csv = rows.map { row in
            row.map { cell in
                let escaped = (isFormula(cell) ? "'" : "") + cell
                return "\"" + escaped.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: ",")
        }.joined(separator: "\r\n")
        return Data((rows.isEmpty ? "" : csv + "\r\n").utf8)
    }
}
