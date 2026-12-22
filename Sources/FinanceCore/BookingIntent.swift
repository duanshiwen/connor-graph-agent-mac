import Foundation

struct BookingIntent: Sendable {
    let manual: ManualPosting?
    let target: PostingSearch.Match?
    struct Statement: Sendable {
        let account, through: String
        let minor: Int64
    }
    private(set) var statement: Statement?
    let channel: String?

    struct Aliases: Sendable {
        let book, revision: String
        let funding, categories: [String: String]
        var originals: [String: String] = [:]
        var editable: [String: PostingSearch.Match] = [:]
        var checks: [String: String] = [:]
        var allowMerchant=false
        var allowNote=false
        var tags:[String:String]=[:]
    }

    static func validID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    init(_ data: Data, aliases: Aliases, currency: Currency) throws {
        try PostingDigests.checkStringObject(data)
        func id(_ fields: [String: Any], _ key: String) throws -> String {
            guard let value = fields[key] as? String, Self.validID(value) else { throw FinanceError.invalid }
            return value
        }
        func amount(_ fields: [String: Any]) throws -> Int64 {
            guard let raw = fields["amount_minor"] as? String, let result = Int64(raw),
                  result > 0, String(result) == raw else { throw FinanceError.invalid }
            return result
        }
        guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(request.keys) == ["tool", "arguments"], request["tool"] as? String == "finance.prepare",
              let arguments = request["arguments"] as? [String: Any],
              Set(arguments.keys) == ["book_id", "action", "expected_revision", "fields"],
              try id(arguments, "book_id") == aliases.book, try id(arguments, "expected_revision") == aliases.revision,
              var action = arguments["action"] as? String,
              var fields = arguments["fields"] as? [String: Any] else { throw FinanceError.invalid }
        if action == "reconcile" {
            guard Set(fields.keys) == ["account_id","cutoff_date","statement_minor"],
                  let account = aliases.checks[try id(fields,"account_id")],
                  let date = fields["cutoff_date"] as? String,validDate(date),
                  let text = fields["statement_minor"] as? String,
                  let n = Int64(text),n != Int64.min,String(n) == text else { throw FinanceError.invalid }
            target = nil
            manual = nil
            channel = nil
            statement = Statement(account:account,through:date,minor:n)
            return
        }
        if action == "correct" || action == "reverse" {
            guard let match = aliases.editable[try id(fields,"tx_id")] else { throw FinanceError.denied }
            target = match
            if action == "reverse" {
                guard Set(fields.keys) == ["tx_id"] else { throw FinanceError.invalid }
                manual = nil
                channel = nil
                return
            }
            guard Set(fields.keys) == ["tx_id","replacement"],
                  let replacement = fields["replacement"] as? [String:Any] else { throw FinanceError.invalid }
            fields = replacement
            action = "create"
        } else { target = nil }
        guard fields["currency"] as? String == currency.rawValue,
              let date = fields["business_date"] as? String, validDate(date),
              let funding = aliases.funding[try id(fields, "account_id")]
        else { throw FinanceError.invalid }
        channel = fields["channel"] == nil ? nil : try id(fields, "channel")
        func supplied(_ key:String,allowed:Bool,limit:Int) throws -> String {
            guard let raw=fields[key] else { return "" }
            guard allowed,let value=raw as? String,(1...limit).contains(value.unicodeScalars.count),
                  !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { throw FinanceError.denied }
            return value
        }
        let merchant=try supplied("merchant",allowed:aliases.allowMerchant,limit:80)
        let note=try supplied("note",allowed:aliases.allowNote,limit:512)
        var ids:[String]=[]
        if let raw=fields["tag_ids"] {
            guard target == nil,let names=raw as? [String],(1...100).contains(names.count),
                  Set(aliases.tags.values).count==aliases.tags.count else { throw FinanceError.denied }
            for name in names {
                guard Self.validID(name),let id=aliases.tags[name],!aliases.tags.values.contains(name),
                      !ids.contains(id) else { throw FinanceError.denied }
                ids.append(id)
            }
        }
        let keys = Set(fields.keys).subtracting(["business_date", "amount_minor", "currency", "account_id", "channel","merchant","note","tag_ids"])
        let total = try amount(fields)
        let kind: Booking.Kind
        var original = ""
        switch action {
        case "transfer":
            guard keys == ["target_account_id"], let target = aliases.funding[try id(fields, "target_account_id")],
                  target != funding else { throw FinanceError.invalid }
            manual = ManualPosting(kind: .transfer, funding: funding, date: date,
                                   lines: [.init(account: target, minor: String(total))],note:note,privateMerchant:merchant,labelIDs:ids)
            return
        case "create":
            guard let type = fields["kind"] as? String, type == "income" || type == "expense" else { throw FinanceError.invalid }
            kind = type == "income" ? .income : .expense
            if keys == ["kind", "category_id"], let target = aliases.categories[try id(fields, "category_id")] {
                manual = ManualPosting(kind: kind, funding: funding, date: date,
                                       lines: [.init(account: target, minor: String(total))],note:note,privateMerchant:merchant,labelIDs:ids)
                return
            }
            guard keys == ["kind", "splits"] else { throw FinanceError.invalid }
        case "refund":
            guard keys == ["original_tx_id", "splits"], let source = aliases.originals[try id(fields, "original_tx_id")]
            else { throw FinanceError.invalid }
            original = source
            kind = .refund
        default: throw FinanceError.invalid
        }
        guard let parts = fields["splits"] as? [[String: Any]], (1...100).contains(parts.count)
        else { throw FinanceError.invalid }
        var remaining = total
        var seen = Set<String>()
        var lines = [ManualPosting.Line]()
        for part in parts {
            let n = try amount(part)
            guard Set(part.keys) == ["category_id", "amount_minor"], n <= remaining,
                  let target = aliases.categories[try id(part, "category_id")], seen.insert(target).inserted
            else { throw FinanceError.invalid }
            remaining -= n
            lines.append(.init(account: target, minor: String(n)))
        }
        guard remaining == 0 else { throw FinanceError.invalid }
        manual = ManualPosting(kind: kind, funding: funding, date: date, lines: lines, note:note,original: original,privateMerchant:merchant,labelIDs:ids)
    }
}
