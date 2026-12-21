#if FINANCE_ISOLATED_TESTS
import Foundation

struct SourceRevision {
    let source: String
    let members: [ImportSourceReview.Member]
    let selected: String

    static func entity(_ key: String) throws -> String {
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw FinanceError.invalid }
        var chars = Array(key.prefix(32))
        chars[12] = "4"
        chars[16] = "a"
        for i in [20,16,12,8] { chars.insert("-", at: i) }
        return String(chars)
    }

    init(_ value: String, id: String) throws {
        let raw = Data(value.utf8)
        guard try PostingDigests.entityCanonical(raw) == value,
              let data = try JSONSerialization.jsonObject(with: raw) as? [Any], data.count == 3,
              let key = data[0] as? String, try Self.entity(key) == id,
              let rows = data[1] as? [[String]], (2...2048).contains(rows.count),
              let choice = data[2] as? String else { throw FinanceError.invalid }
        func account(_ s: String) -> Bool {
            (1...64).contains(s.utf8.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        }
        var tx = Set<String>()
        let items = try rows.map { row -> ImportSourceReview.Member in
            guard row.count == 6, PostingDigests.validID(row[0]), PostingDigests.validID(row[1]),
                  tx.insert(row[1]).inserted, validDate(row[2]), account(row[3]), account(row[4]), row[3] != row[4],
                  let price = Int64(row[5]), price > 0, String(price) == row[5] else { throw FinanceError.invalid }
            return .init(operation: row[0], transaction: row[1], day: row[2], expense: row[3], funding: row[4], amount: price)
        }
        guard try ImportSourceReview.resolve(key, members: items).disputed == items,
              choice.isEmpty || items.contains(where: { $0.operation == choice }) else { throw FinanceError.invalid }
        source = key
        members = items
        selected = choice
    }
}

extension ImportSourceReview {
    func reviewedTotal(_ view: EntityStream) throws -> Int64 {
        var amount = total
        guard view.waiting.isEmpty else { return amount }
        for group in groups where !group.disputed.isEmpty {
            let id = try SourceRevision.entity(group.source)
            guard !view.conflicts.contains(id), let cell = view.values[id], cell.kind == "source",
                  view.heads[id] == [cell.operation] else { continue }
            let decision = try SourceRevision(cell.value, id: id)
            guard decision.source == group.source, decision.members == group.disputed,
                  let selected = group.disputed.first(where: { $0.operation == decision.selected }) else { continue }
            try ImportBatchEvent.add(selected.amount, to: &amount)
        }
        return amount
    }
}
#endif
