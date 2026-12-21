#if FINANCE_ISOLATED_TESTS
import Foundation

struct EntityLedger: Sendable {
    let ledger: Ledger
    let totals: Statement
    let names, mappings, rules: [String:String]
    let archived: Set<String>

    init(_ view: EntityStream) throws {
        guard view.waiting.isEmpty, view.conflicts.isEmpty else { throw FinanceError.stale }
        var accounts = [String:AccountKind](), names = [String:String](), archived = Set<String>()
        var mappings = [String:String](), rules = [String:String]()
        var currency: Currency?
        for cell in view.values.values where cell.kind != "posting" {
            let data = Data(cell.value.utf8)
            let fields = try JSONDecoder().decode([String].self, from: data)
            guard fields.count >= 2, try PostingDigests.entityCanonical(data) == cell.value,
                  fields.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      $0.rangeOfCharacter(from: .controlCharacters) == nil &&
                      $0.utf8.elementsEqual($0.precomposedStringWithCanonicalMapping.utf8) }) else { throw FinanceError.invalid }
            let code = fields[0], value = fields[1]
            switch cell.kind {
            case "account", "category":
                guard fields.count == 4, code.range(of: "^[a-z][a-z0-9]{0,31}$", options: .regularExpression) != nil,
                      let kind = AccountKind(rawValue: value),
                      (cell.kind == "account" ? [AccountKind.asset,.liability] : [AccountKind.income,.expense]).contains(kind),
                      accounts.updateValue(kind, forKey: code) == nil,
                      ["archived","open"].contains(fields[3]) else { throw FinanceError.invalid }
                names[code] = fields[2]
                if fields[3] == "archived" { archived.insert(code) }
            case "mapping":
                guard fields.count == 2, mappings.updateValue(value, forKey: code) == nil else { throw FinanceError.invalid }
            case "rule":
                guard fields.count == 2, rules.updateValue(value, forKey: code) == nil else { throw FinanceError.invalid }
            case "preference":
                guard fields.count == 2, currency == nil, value == "Asia/Shanghai", let unit = Currency(rawValue: code)
                else { throw FinanceError.invalid }
                currency = unit
            default: throw FinanceError.invalid
            }
        }
        guard let currency, !accounts.isEmpty,
              mappings.values.allSatisfy({ !archived.contains($0) && (accounts[$0] == .asset || accounts[$0] == .liability) }),
              rules.values.allSatisfy({ !archived.contains($0) && (accounts[$0] == .income || accounts[$0] == .expense) })
        else { throw FinanceError.invalid }
        var postings = [Posting]()
        for (id, cell) in view.values.sorted(by: { $0.key < $1.key }) where cell.kind == "posting" {
            guard let row = try JSONSerialization.jsonObject(with: Data(cell.value.utf8)) as? [Any], row.count == 3,
                  let day = row[0] as? String, day < "9999-12-31", row[1] as? String == currency.rawValue,
                  let entries = row[2] as? [[String]] else { throw FinanceError.invalid }
            let lines = try entries.map { line -> Entry in
                guard line.count == 2, let amount = Int64(line[1]) else { throw FinanceError.invalid }
                return try Entry(line[0], amount)
            }
            postings.append(Posting(id: id, business_date: day, entries: lines))
        }
        ledger = Ledger(currency: currency, timezone: "Asia/Shanghai", accounts: accounts, transactions: postings)
        totals = try ledger.statement(from: "0001-01-01", until: "9999-12-31", liquid: [])
        self.names = names
        self.rules = rules
        self.mappings = mappings
        self.archived = archived
    }
}
#endif
