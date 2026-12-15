import Foundation

private struct PreferenceField: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }

    static func check(_ decoder: Decoder, allowed: Set<String>) throws {
        let keys = try decoder.container(keyedBy: Self.self).allKeys
        guard keys.allSatisfy({ allowed.contains($0.stringValue) }) else { throw FinanceError.invalid }
    }
}

struct BookPreferences: Codable, Equatable, Sendable {
    enum Grain: String, Codable, Sendable { case day, week }
    struct Rule: Codable, Equatable, Identifiable, Sendable {
        var id = financeID()
        var merchant = ""
        var funding = "*"
        var category = ""
        var priority = 1
        var enabled = true

        static func == (a: Rule, b: Rule) -> Bool {
            a.id == b.id && a.merchant.utf8.elementsEqual(b.merchant.utf8) && a.funding == b.funding &&
            a.category == b.category && a.priority == b.priority && a.enabled == b.enabled
        }
    }
    var grain = Grain.day
    var rules: [Rule] = []

    func validate(in journal: Journal) throws {
        guard rules.count <= 256 else { throw FinanceError.invalid }
        var ids = Set<String>(), priorities = Set<Int>()
        for row in rules {
            guard let uuid = UUID(uuidString: row.id), uuid.uuidString.lowercased() == row.id,
                  uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2, ids.insert(row.id).inserted,
                  (1...9999).contains(row.priority), priorities.insert(row.priority).inserted,
                  (1...80).contains(row.merchant.unicodeScalars.count),
                  row.merchant.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
                  row.merchant.utf8.contains(where: { $0 != 32 }),
                  row.funding == "*" || Self.funding(row.funding, in: journal),
                  journal.ledger.accounts[row.category] == .expense, !journal.archived.contains(row.category)
            else { throw FinanceError.invalid }
        }
    }

    private static func funding(_ name: String, in journal: Journal) -> Bool {
        let kind = journal.ledger.accounts[name]
        return !journal.archived.contains(name) && (kind == .asset || kind == .liability)
    }

    func suggestion(for booking: Booking, in journal: Journal) -> String? {
        guard booking.correction == nil, booking.kind == .expense, booking.counterparty.isEmpty,
              Self.funding(booking.account, in: journal) else { return nil }
        return rules.filter {
            $0.enabled && ($0.funding == "*" || $0.funding == booking.account) &&
            $0.merchant.utf8.elementsEqual(booking.merchant.utf8) &&
            journal.ledger.accounts[$0.category] == .expense && !journal.archived.contains($0.category)
        }.min { $0.priority < $1.priority }?.category
    }
}

extension BookPreferences.Rule {
    init(from decoder: Decoder) throws {
        try PreferenceField.check(decoder, allowed: ["id", "merchant", "funding", "category", "priority", "enabled"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        merchant = try values.decode(String.self, forKey: .merchant)
        funding = try values.decode(String.self, forKey: .funding)
        category = try values.decode(String.self, forKey: .category)
        priority = try values.decode(Int.self, forKey: .priority)
        enabled = try values.decode(Bool.self, forKey: .enabled)
    }
}

extension BookPreferences {
    init(from decoder: Decoder) throws {
        try PreferenceField.check(decoder, allowed: ["grain", "rules"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        grain = try values.decode(Grain.self, forKey: .grain)
        rules = try values.decode([Rule].self, forKey: .rules)
    }
}

struct PreferenceRevision: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case replace }
    let action: Action
    let parent: String?
    let snapshot: BookPreferences
}

extension PreferenceRevision {
    init(from decoder: Decoder) throws {
        try PreferenceField.check(decoder, allowed: ["action", "parent", "snapshot"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        action = try values.decode(Action.self, forKey: .action)
        parent = try values.decodeIfPresent(String.self, forKey: .parent)
        snapshot = try values.decode(BookPreferences.self, forKey: .snapshot)
    }
}

extension Journal {
    var preferenceHistory: [Operation] {
        history.values.filter { $0.command.preferences != nil }.sorted { ($0.sequence ?? 0) > ($1.sequence ?? 0) }
    }
    var preferences: BookPreferences {
        preferenceHistory.first?.command.preferences?.snapshot ?? BookPreferences()
    }
}

extension FinanceService {
    func preparePreferences(_ value: BookPreferences, parent: String?, book: String) throws -> Preview {
        let journal = try snapshot()
        guard journal.bookID == book else { throw FinanceError.denied }
        let revision = PreferenceRevision(action: .replace, parent: parent, snapshot: value)
        return try prepare(Mutation(requestID: financeID(), bookID: book, currency: journal.ledger.currency,
                                    changes: [], preferences: revision))
    }
}
