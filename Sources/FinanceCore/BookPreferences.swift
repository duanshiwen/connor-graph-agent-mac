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
    struct Label: Codable, Identifiable, Equatable, Sendable {
        var id=financeID()
        let name:String
        var archived=false
    }

    struct Association: Codable, Equatable, Sendable {
        let label,transaction,version:String
    }

    struct Labels: Codable,Equatable,Sendable {
        var items:[Label]=[]
        var links:[Association]=[]

        func validate(from prior:Self,in journal:Journal) throws {
            guard items.count<=256,links.count<=4096 else { throw FinanceError.invalid }
            var names=Set<String>(),ids=Set<String>(),changes=0
            var old=Dictionary(uniqueKeysWithValues:prior.items.map { ($0.id,$0) })
            for item in items {
                guard let uuid=UUID(uuidString:item.id),uuid.uuidString.lowercased()==item.id,
                      uuid.uuid.6>>4==4,uuid.uuid.8>>6==2,ids.insert(item.id).inserted,
                      (1...80).contains(item.name.unicodeScalars.count),
                      item.name.trimmingCharacters(in:.whitespacesAndNewlines)==item.name,
                      item.name.utf8.elementsEqual(item.name.precomposedStringWithCanonicalMapping.utf8),
                      item.name.rangeOfCharacter(from:.controlCharacters)==nil,names.insert(item.name.lowercased()).inserted
                else { throw FinanceError.invalid }
                if let previous=old.removeValue(forKey:item.id) {
                    guard previous.name==item.name else { throw FinanceError.invalid }
                    if previous.archived != item.archived { changes+=1 }
                } else {
                    guard !item.archived else { throw FinanceError.invalid }
                    changes+=1
                }
            }
            guard old.isEmpty else { throw FinanceError.invalid }
            let enabled=Set(items.filter { !$0.archived }.map(\.id))
            let active=Set(journal.ledger.transactions.map(\.id))
            var existing=Dictionary(uniqueKeysWithValues:prior.links.map { ([$0.label,$0.transaction],$0.version) })
            var used=Set<[String]>()
            for link in links {
                let key=[link.label,link.transaction]
                guard ids.contains(link.label),used.insert(key).inserted else { throw FinanceError.invalid }
                if existing.removeValue(forKey:key)==link.version { continue }
                guard enabled.contains(link.label),active.contains(link.transaction),journal.heads[link.transaction]==link.version
                else { throw FinanceError.stale }
                changes+=1
            }
            guard changes+existing.count<=1 else { throw FinanceError.invalid }
        }
    }
    var labels:Labels?
    var suggestedCategory:String?
    var suggestedTag:String?
    var parents:[String:String]?

    var grain = Grain.day
    var rules: [Rule] = []

    func validate(in journal: Journal) throws {
        let old=journal.preferences.labels
        let prior=journal.preferences.parents ?? [:]
        let tree=parents ?? [:]
        guard Set(prior.keys).union(tree.keys).filter({ prior[$0] != tree[$0] }).count<=1,
              tree.count<=journal.ledger.accounts.count else { throw FinanceError.invalid }
        var complete=Set<String>()
        for child in tree.keys {
            guard let type=journal.ledger.accounts[child],type == .expense || type == .income else { throw FinanceError.invalid }
            var seen=Set<String>(),node=child
            while !complete.contains(node),let parent=tree[node] {
                guard seen.insert(node).inserted,journal.ledger.accounts[parent]==type else { throw FinanceError.invalid }
                node=parent
            }
            complete.formUnion(seen)
        }
        guard old==nil || labels != nil else { throw FinanceError.invalid }
        try labels?.validate(from:old ?? .init(),in:journal)
        if let tag=suggestedTag,labels?.items.contains(where:{ $0.id==tag && !$0.archived }) != true { throw FinanceError.invalid }
        if let key=suggestedCategory,journal.ledger.accounts[key] != .expense || journal.archived.contains(key) { throw FinanceError.invalid }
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
        if let rule=match(merchant:booking.merchant,funding:booking.account,in:journal) { return rule.category }
        guard let code=suggestedCategory,journal.ledger.accounts[code] == .expense,!journal.archived.contains(code) else { return nil }
        return code
    }

    func match(merchant:String,funding:String,in journal:Journal) -> Rule? {
        guard Self.funding(funding,in:journal) else { return nil }
        return rules.filter {
            $0.enabled && ($0.funding == "*" || $0.funding == funding) &&
            $0.merchant.utf8.elementsEqual(merchant.utf8) &&
            journal.ledger.accounts[$0.category] == .expense && !journal.archived.contains($0.category)
        }.min { $0.priority < $1.priority }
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
        try PreferenceField.check(decoder, allowed: ["grain", "rules", "labels", "suggestedCategory", "suggestedTag", "parents"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        grain = try values.decode(Grain.self, forKey: .grain)
        rules = try values.decode([Rule].self, forKey: .rules)
        labels=try values.decodeIfPresent(Labels.self,forKey:.labels)
        suggestedCategory=try values.decodeIfPresent(String.self,forKey:.suggestedCategory)
        suggestedTag=try values.decodeIfPresent(String.self,forKey:.suggestedTag)
        parents=try values.decodeIfPresent([String:String].self,forKey:.parents)
    }
}

final class PreferenceRevision: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case replace }
    let action: Action
    let parent: String?
    let snapshot: BookPreferences

    init(action: Action, parent: String?, snapshot: BookPreferences) {
        self.action = action
        self.parent = parent
        self.snapshot = snapshot
    }

    static func == (lhs: PreferenceRevision, rhs: PreferenceRevision) -> Bool {
        lhs.action == rhs.action && lhs.parent == rhs.parent && lhs.snapshot == rhs.snapshot
    }

    init(from decoder: Decoder) throws {
        try PreferenceField.check(decoder, allowed: ["action", "parent", "snapshot"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        action = try values.decode(Action.self, forKey: .action)
        parent = try values.decodeIfPresent(String.self, forKey: .parent)
        snapshot = try values.decode(BookPreferences.self, forKey: .snapshot)
    }
}

extension Journal {
    func ruleCorrection(_ match:PostingSearch.Match) throws -> (Mutation,String) {
        _ = try match.reversal(in:self)
        let row=match.posting
        guard let version=match.versions.last?.id,let merchant=row.privateMerchant,!merchant.isEmpty,
              row.strong_key == nil,row.original_tx_id == nil,row.initialLabelIDs == nil,row.refundHold == nil,
              row.entries.count == 2,row.entries[0].amount > 0,ledger.accounts[row.entries[0].account] == .expense,
              !archived.contains(row.entries[0].account),
              !ledger.transactions.contains(where:{ $0.original_tx_id == row.id }),
              !originalLinks.values.contains(where:{ $0[row.id] != nil }),
              !history.values.contains(where:{ $0.command.schedule?.paid?.operation == version }),
              let parent=preferenceHistory.first?.id,
              preferences.labels?.links.contains(where:{ $0.transaction == row.id && $0.version == version }) != true,
              let rule=preferences.match(merchant:merchant,funding:row.entries[1].account,in:self),
              rule.category != row.entries[0].account else { throw FinanceError.invalid }
        let draft=ManualPosting(kind:.expense,funding:row.entries[1].account,date:row.business_date,
            lines:[.init(account:rule.category,minor:String(row.entries[0].amount))],note:row.note ?? "",
            privateMerchant:merchant,paymentChannel:row.paymentChannel ?? "")
        let command=try draft.command(in:self,replacing:match)
        let detail="原版本 "+version+" · 偏好版本 "+parent+"\n规则 "+rule.id+" · 优先级 "+String(rule.priority)
        return (command,detail+"\n"+row.entries[0].account+" → "+rule.category)
    }

    var preferenceHistory: [Operation] {
        history.values.filter { $0.command.preferences != nil || $0.command.changes.first?.replacement?.initialLabelIDs != nil }.sorted { ($0.sequence ?? 0) > ($1.sequence ?? 0) }
    }
    var preferences: BookPreferences {
        let revisions = preferenceHistory
        var value = revisions.first { $0.command.preferences != nil }?.command.preferences?.snapshot ?? BookPreferences()
        for operation in revisions.prefix(while: { $0.command.preferences == nil }).reversed() {
            guard let row = operation.command.changes.first?.replacement, let ids = row.initialLabelIDs else { continue }
            for id in ids {
                value.labels?.links.append(.init(label:id, transaction:row.id, version:operation.id))
            }
        }
        return value
    }

    func labelNames(for posting: Posting) -> [String] {
        guard let ids = posting.initialLabelIDs, let labels = preferences.labels else { return [] }
        return labels.items.filter { ids.contains($0.id) }.map(\.name)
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
