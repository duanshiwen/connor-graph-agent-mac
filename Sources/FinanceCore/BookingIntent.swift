import Foundation

struct BookingIntent: Sendable {
    let manual: ManualPosting
    let channel: String?

    struct Aliases: Sendable {
        let book, revision: String
        let funding, categories: [String: String]
    }

    private static func validID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    init(_ data: Data, aliases: Aliases, currency: Currency) throws {
        try PostingDigests.checkStringObject(data)
        let required: Set<String> = ["kind", "business_date", "amount_minor", "currency", "account_id", "category_id"]
        guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(request.keys) == ["tool", "arguments"], request["tool"] as? String == "finance.prepare",
              let arguments = request["arguments"] as? [String: Any],
              Set(arguments.keys) == ["book_id", "action", "expected_revision", "fields"],
              arguments["action"] as? String == "create",
              let book = arguments["book_id"] as? String, Self.validID(book), book == aliases.book,
              let revision = arguments["expected_revision"] as? String, Self.validID(revision), revision == aliases.revision,
              let fields = arguments["fields"] as? [String: String],
              Set(fields.keys) == required || Set(fields.keys) == required.union(["channel"]),
              fields["channel"].map(Self.validID) ?? true,
              let kind = fields["kind"], kind == "expense" || kind == "income",
              fields["currency"] == currency.rawValue, let date = fields["business_date"], validDate(date),
              let amount = fields["amount_minor"], let n = Int64(amount), n > 0, String(n) == amount,
              let account = fields["account_id"], Self.validID(account), let funding = aliases.funding[account],
              let category = fields["category_id"], Self.validID(category), let target = aliases.categories[category]
        else { throw FinanceError.invalid }
        manual = ManualPosting(kind: kind == "expense" ? .expense : .income, funding: funding, date: date,
                               lines: [.init(account: target, minor: amount)])
        channel = fields["channel"]
    }
}
