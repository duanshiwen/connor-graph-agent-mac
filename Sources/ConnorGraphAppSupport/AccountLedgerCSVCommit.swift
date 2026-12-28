import Foundation
import CryptoKit

/// Read-only reconstruction of each saved row before projecting proposed postings.
enum AccountLedgerCSVCommit {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    private static func object(_ v: Record, _ k: String) -> Record? { if case let .object(o)? = v[k] { return o }; return nil }
    private static func records(_ v: Record, _ k: String) -> [Record] { if case let .array(a)? = v[k] { return a.compactMap { if case let .object(o) = $0 { return o }; return nil } }; return [] }
    private static func literal(_ a: ConnorJSONValue?, _ b: ConnorJSONValue?) throws -> Bool { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(a) == encoder.encode(b) }
    private static func minor(_ n: Decimal) -> ConnorJSONValue { .string(NSDecimalNumber(decimal: n).stringValue) }
    private static func hash(_ fields: [String]) -> String { var h = SHA256(); for s in fields { h.update(data: Data((String(s.utf8.count) + ":").utf8)); h.update(data: Data(s.utf8)) }; return h.finalize().map { String(format: "%02x",$0) }.joined() }
    static func preview(book: Record, view: Record, rows: [Record], mapped: Record?, accounts: [Record], transactions: [Record], conflicts: [Record], offset: Int, limit: Int, sources: [Record] = [], draft: Record? = nil) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit), let root = object(view,"review") else { throw AccountLedgerError.invalid("预览分页或核对快照无效。") }
        let bookID = text(book,"id"); let complete = view["complete"] == .bool(true); let current = mapped.map { text($0,"basis") == text(root,"sourceBasis") } ?? false; var blocks = Set<String>()
        if !complete { blocks.insert("review_incomplete") }; if !current { blocks.insert("stale_basis") }; if mapped?["readyForReview"] != .bool(true) { blocks.insert("source_unavailable") }; if rows.contains(where: { ["review","error"].contains(text($0,"status")) }) { blocks.insert("unresolved_rows") }
        let bindings = Set(sources.filter { text($0,"kind") == "csv_binding" }.map { text($0,"id") })
        if let draft, !bindings.isEmpty, rows.contains(where: { row in ["new","linked"].contains(text(row,"status")) && bindings.contains("import_binding_" + String(AccountLedgerCSVBatch.fileRowKey(book: bookID,sha: text(draft,"textSha256"),delimiter: text(draft,"delimiter"),row: AccountLedgerImportDraft.integer(row,"rowIndex") ?? 0).prefix(24))) }) { blocks.insert("file_row_already_bound") }
        var proposed: [Record] = []; var linked: [String] = []; let transactionMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) })
        if complete, current, let mapped {
            let originals = Dictionary(uniqueKeysWithValues: records(mapped,"rows").map { (AccountLedgerImportDraft.integer($0,"rowIndex") ?? 0,$0) }); let prefix = "preview_" + UUID().uuidString.replacingOccurrences(of: "-",with: "") + "_"
            for row in rows {
                let index = AccountLedgerImportDraft.integer(row,"rowIndex") ?? 0
                guard let fresh = originals[index], ["sourceId","sourceRevisionId"].allSatisfy({ text(row,$0) == text(fresh,$0) }), row["startLine"] == fresh["startLine"], text(row,"baseStatus") == text(fresh,"status"), text(row,"baseReason") == text(fresh,"reason"), try literal(row["proposal"],fresh["proposal"]) else { blocks.insert("review_content_changed"); continue }
                let status = text(row,"status"); if !["new","linked"].contains(status) { continue }
                guard let p = object(fresh,"proposal"), ["new","review"].contains(text(fresh,"status")), text(fresh,"status") != "review" || text(fresh,"reason") == "same_day_amount" else { blocks.insert("review_content_changed"); continue }
                if status == "linked" {
                    let id = text(row,"linkedTransactionId")
                    guard let tx = transactionMap[id], tx["voided"] != .bool(true), text(tx,"revisionId") == text(row,"linkedRevisionId"), text(tx,"kind") == text(p,"kind"), text(tx,"businessDate") == text(p,"businessDate") else { blocks.insert("linked_transaction_changed"); continue }
                    let total = try records(tx,"entries").reduce(Decimal.zero) { sum,e in let n = try AccountLedgerContract.minor(text(e,"amountMinor")); return n > 0 ? sum + n : sum }
                    if NSDecimalNumber(decimal: total).stringValue != text(p,"amountMinor") { blocks.insert("linked_transaction_changed") } else { linked.append(id) }
                } else {
                    var id = prefix + String(index); while transactionMap[id] != nil { id += "x" }
                    var candidate = AccountLedgerContract.newRecord(id: id,bookID: bookID); candidate["kind"] = .string(text(p,"kind")); candidate["businessDate"] = .string(text(p,"businessDate")); candidate["note"] = .string(text(p,"note")); candidate["entries"] = .array([.object(["accountId": .string(text(p,"fromAccountId")),"amountMinor": .string("-" + text(p,"amountMinor"))]),.object(["accountId": .string(text(p,"toAccountId")),"amountMinor": .string(text(p,"amountMinor"))])]); try AccountLedgerContract.validate(collection: "finance_transactions",value: candidate); proposed.append(candidate)
                }
            }
        }
        let pending = try AccountLedgerProjection.pending(book: bookID,accounts: accounts,transactions: transactions,conflicts: conflicts)
        if linked.contains(where: { pending.contains($0) }) { blocks.insert("linked_dependency_pending") }
        if !proposed.isEmpty { let after = try AccountLedgerProjection.pending(book: bookID,accounts: accounts,transactions: transactions + proposed,conflicts: conflicts); if proposed.contains(where: { after.contains(text($0,"id")) }) { blocks.insert("new_dependency_pending") } }
        var impacts: [Record] = []; var impact: Record = [:]
        if blocks.isEmpty {
            var before: [String: Decimal] = [:]; var delta: [String: Decimal] = [:]; let accountMap = Dictionary(uniqueKeysWithValues: accounts.map { (text($0,"id"),$0) })
            for tx in transactions where tx["voided"] != .bool(true) && !pending.contains(text(tx,"id")) { for e in records(tx,"entries") { let id = text(e,"accountId"); before[id,default: 0] += try AccountLedgerContract.minor(text(e,"amountMinor")) } }
            for tx in proposed { for e in records(tx,"entries") { let id = text(e,"accountId"); delta[id,default: 0] += try AccountLedgerContract.minor(text(e,"amountMinor")) } }
            var expense = Decimal.zero; var income = Decimal.zero; var net = Decimal.zero
            for id in delta.keys.sorted() {
                guard let a = accountMap[id], let n = delta[id] else { throw AccountLedgerError.invalid("候选分录的账户尚未齐备。") }; let type = text(a,"accountType"); let funds = ["asset","liability"].contains(type); if funds { net += n } else if type == "expense" { expense += n } else if type == "income" { income -= n }; let old = before[id,default: 0]
                impacts.append(["accountId": .string(id),"name": .string(text(a,"name")),"accountType": .string(type),"measure": .string(funds ? (a["openingKnown"] == .bool(true) ? "book_balance" : "recorded_movement") : "cumulative_postings"),"beforeMinor": minor(old),"deltaMinor": minor(n),"afterMinor": minor(old + n)])
            }
            impact = ["expenseDeltaMinor": minor(expense),"incomeDeltaMinor": minor(income),"surplusDeltaMinor": minor(income - expense),"netAssetsDeltaMinor": minor(net)]
        }
        return ["state": .string("commit_preview"),"bookId": .string(bookID),"currency": .string(text(book,"currency")),"reviewId": .string(text(root,"id")),"reviewRevisionId": .string(text(root,"revisionId")),"reviewDigest": .string(text(root,"reviewDigest")),"sourceBasis": .string(text(root,"sourceBasis")),"complete": .bool(complete),"isCurrentBasis": .bool(current),"readyForCommit": .bool(blocks.isEmpty),"blockingReasons": .array(blocks.sorted().map(ConnorJSONValue.string)),"counts": root["counts"] ?? .object([:]),"totalRowCount": root["rowCount"] ?? .number(0),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(rows.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"balanceScope": .string("all_recorded_dates"),"accountImpacts": .array(impacts.map(ConnorJSONValue.object)),"impact": .object(impact),"basis": .string(hash(["csv-commit-preview-v1",bookID,text(root,"id"),text(root,"revisionId"),text(root,"reviewDigest"),mapped.map { text($0,"basis") } ?? ""])),"deduplicationCoverage": .string("manual_and_day_amount_only"),"postedTransactionCount": .number(0)]
    }
}
