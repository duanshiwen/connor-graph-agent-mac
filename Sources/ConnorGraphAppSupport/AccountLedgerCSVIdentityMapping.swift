import Foundation
import CryptoKit

/// Identity evidence only. This preview never creates a transaction or a binding.
enum AccountLedgerCSVIdentityMapping {
    typealias Record = [String: ConnorJSONValue]
    struct Snapshot {
        let book: Record; let review: Record; let draft: Record?; let sources: [Record]; let transactions: [Record]
        let pending: Set<String>; let compensated: Set<String>; let conflicts: [Record]; let occupied: Set<String>
    }
    private static func text(_ v: Record?, _ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private static func number(_ n: Int) -> ConnorJSONValue { .number(Double(n)) }
    private static func hash(_ fields: [String]) -> String { var data = Data(); for s in fields { data.append(Data("\(s.utf8.count):".utf8)); data.append(Data(s.utf8)) }; return SHA256.hash(data: data).map { String(format: "%02x",$0) }.joined() }
    static func mapping(book: String, value: Record, columns: Int?) throws -> Record {
        guard Set(value.keys) == Set(["platform","sourceAccount","eventType","transactionIdColumn"]), let column = AccountLedgerImportDraft.integer(value,"transactionIdColumn"), (0...255).contains(column), columns.map({ column < $0 }) ?? true else { throw AccountLedgerError.invalid("请选择有效的平台、来源账户、事件类型和交易号列。") }
        var identity: Record = ["externalTransactionId": .string("identity-probe")]
        for f in ["platform","sourceAccount","eventType"] { guard case .string? = value[f] else { throw AccountLedgerError.invalid("来源标识必须为文本。") }; identity[f] = value[f] }
        _ = try AccountLedgerExternalIdentity.key(book: book,identity: identity); return value
    }
    private static func financialMatch(_ tx: Record, _ proposal: Record) throws -> Bool {
        guard text(tx,"kind") == text(proposal,"kind"), case let .array(entries)? = tx["entries"], entries.count == 2 else { return false }
        let amount = try AccountLedgerContract.minor(text(proposal,"amountMinor")); var from = false; var to = false
        for entry in entries { guard case let .object(e) = entry else { return false }; let n = try AccountLedgerContract.minor(text(e,"amountMinor")); if text(e,"accountId") == text(proposal,"fromAccountId") && n == -amount { from = true }; if text(e,"accountId") == text(proposal,"toAccountId") && n == amount { to = true } }; return from && to
    }
    static func preview(_ s: Snapshot, config: Record, offset: Int, limit: Int, allRows: Bool = false) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit), case let .object(root)? = s.review["review"], let total = AccountLedgerImportDraft.integer(root,"rowCount") else { throw AccountLedgerError.invalid("预览分页或核对快照无效。") }
        var columns: Int?; if let draft = s.draft { columns = try AccountLedgerImportDraft.strings(draft,"headers").count }
        let book = text(s.book,"id"); let m = try mapping(book: book,value: config,columns: columns); let column = AccountLedgerImportDraft.integer(m,"transactionIdColumn")!
        let members = Dictionary(s.sources.filter { text($0,"kind") == "csv_review_row" && text($0,"reviewId") == text(root,"id") }.compactMap { r -> (Int,Record)? in guard let i = AccountLedgerImportDraft.integer(r,"rowIndex") else { return nil }; return (i,r) },uniquingKeysWith: { first,_ in first })
        let sources = Dictionary(s.sources.map { (text($0,"id"),$0) },uniquingKeysWith: { first,_ in first }); let transactions = Dictionary(s.transactions.map { (text($0,"id"),$0) },uniquingKeysWith: { first,_ in first })
        let bookConflict = s.conflicts.contains { text($0,"collection") == "finance_books" && text($0,"id") == book }; let sourceConflicts = Set(s.conflicts.filter { text($0,"collection") == "finance_sources" }.map { text($0,"id") }); var cache: [String: Record] = [:]; var rows: [Record] = []
        if total > 0 { for index in 1...total {
            let member = members[index]; let sourceID = text(member,"sourceId"); let candidate = sources[sourceID]; let source = candidate.flatMap { text($0,"kind") == "csv_row" && text($0,"batchId") == text(root,"draftId") ? $0 : nil }
            var row: Record = ["rowIndex": number(index),"reviewRowId": .string(text(member,"id")),"reviewRowRevisionId": .string(text(member,"revisionId")),"sourceId": .string(sourceID),"capturedSourceRevisionId": .string(text(member,"sourceRevisionId")),"sourceRevisionId": .string(text(source,"revisionId")),"reviewStatus": .string(text(member,"status")),"status": .string("review"),"reason": .string("review_member_missing"),"dateVariant": .bool(false)]
            guard let member else { rows.append(row); continue }
            if text(member,"status") == "skip" { row["status"] = .string("skip"); row["reason"] = .string("review_skipped"); rows.append(row); continue }
            guard text(member,"status") != "error", case let .object(proposal)? = member["proposal"] else { row["status"] = .string("error"); row["reason"] = .string("financial_review_error"); rows.append(row); continue }
            for f in ["businessDate","amountMinor","kind"] { row[f] = .string(text(proposal,f)) }
            guard s.draft != nil, let source, case let .array(cells)? = source["cells"], column < cells.count, cells.count == columns, source["parseError"] == nil else { row["status"] = .string("error"); row["reason"] = .string("source_unavailable"); rows.append(row); continue }
            let identity: Record = ["platform": m["platform"]!,"sourceAccount": m["sourceAccount"]!,"eventType": m["eventType"]!,"externalTransactionId": cells[column]]
            let key: String; do { key = try AccountLedgerExternalIdentity.key(book: book,identity: identity) } catch { row["status"] = .string("error"); row["reason"] = .string("external_identity_invalid"); rows.append(row); continue }
            let id = "external_source_" + key.prefix(24); row["identity"] = .object(identity); row["identityKey"] = .string(key); row["bindingId"] = .string(id); let binding = sources[id]; let packet: Record
            if let binding { if let cached = cache[key] { packet = cached } else { let target = transactions[text(binding,"transactionId")]; packet = try AccountLedgerExternalIdentity.lookup(book: book,identity: identity,binding: binding,occupied: s.occupied.contains(id),transaction: target,bookConflict: bookConflict,identityConflict: sourceConflicts.contains(id),transactionPending: s.pending.contains(text(target,"id")),compensated: s.compensated.contains(text(target,"id"))); cache[key] = packet } }
            else { packet = ["status": .string(bookConflict || sourceConflicts.contains(id) ? "pending" : s.occupied.contains(id) ? "reserved" : "unbound")] }
            let state = text(packet,"status"); row["identityStatus"] = .string(state); row["status"] = .string(state == "unbound" ? "unbound" : "review"); row["reason"] = .string("identity_" + state)
            if let binding { row["bindingRevisionId"] = .string(text(binding,"revisionId")); row["transactionId"] = .string(text(binding,"transactionId")); row["capturedTargetRevisionId"] = .string(text(binding,"transactionRevisionId")) }
            if case let .object(tx)? = packet["transaction"] {
                row["currentTargetRevisionId"] = .string(text(tx,"revisionId")); row["transactionBusinessDate"] = .string(text(tx,"businessDate"))
                if state == "bound" { if text(member,"status") == "linked" && text(member,"linkedTransactionId") != text(tx,"id") { row["reason"] = .string("identity_link_target_mismatch") } else if try !financialMatch(tx,proposal) { row["reason"] = .string("identity_financial_mismatch") } else { let variant = text(tx,"businessDate") != text(proposal,"businessDate"); row["status"] = .string("bound"); row["dateVariant"] = .bool(variant); row["reason"] = .string(variant ? "same_external_identity_date_variant" : "same_external_identity") } }
            }; rows.append(row)
        } }
        var frequencies: [String: Int] = [:]; for row in rows where text(row,"status") == "unbound" { frequencies[text(row,"identityKey"),default: 0] += 1 }; for i in rows.indices where text(rows[i],"status") == "unbound" && frequencies[text(rows[i],"identityKey"),default: 0] > 1 { rows[i]["status"] = .string("review"); rows[i]["reason"] = .string("duplicate_identity_in_file") }
        var counts = ["unbound": 0,"bound": 0,"review": 0,"skip": 0,"error": 0]; for row in rows { counts[text(row,"status"),default: 0] += 1 }; let complete = s.review["complete"] == .bool(true); let current = s.review["isCurrentBasis"] == .bool(true); var blocks: [String] = []; if !complete { blocks.append("review_incomplete") }; if !current { blocks.append("stale_review_basis") }; if counts["error",default: 0] > 0 { blocks.append("invalid_identity_rows") }
        var fields = ["csv-identity-mapping-v1",book,text(root,"id"),text(root,"revisionId"),text(root,"reviewDigest"),text(root,"sourceBasis"),text(s.review,"currentBasis"),complete ? "1" : "0",current ? "1" : "0",text(m,"platform"),text(m,"sourceAccount"),text(m,"eventType"),String(column),String(total)]
        for row in rows { fields.append(String(AccountLedgerImportDraft.integer(row,"rowIndex")!)); for f in ["reviewRowId","reviewRowRevisionId","sourceId","capturedSourceRevisionId","sourceRevisionId","reviewStatus","status","reason","identityKey","bindingId","bindingRevisionId","transactionId","capturedTargetRevisionId","currentTargetRevisionId"] { fields.append(text(row,f)) }; fields.append(row["dateVariant"] == .bool(true) ? "1" : "0") }
        return ["state": .string("csv_identity_mapping_preview"),"bookId": .string(book),"reviewId": .string(text(root,"id")),"reviewRevisionId": .string(text(root,"revisionId")),"mapping": .object(m),"reviewComplete": .bool(complete),"isCurrentReviewBasis": .bool(current),"readyForIdentityPlan": .bool(blocks.isEmpty),"blockingReasons": .array(blocks.map { .string($0) }),"identityCounts": .object(counts.mapValues(number)),"totalRowCount": number(total),"offset": number(offset),"limit": number(limit),"hasMore": .bool(!allRows && offset + limit < total),"rows": .array((allRows ? rows : Array(rows.dropFirst(offset).prefix(limit))).map { .object($0) }),"basis": .string(hash(fields)),"postedTransactionCount": number(0)]
    }
}

extension AccountLedgerService {
    public func previewCSVIdentityMapping(bookID: String, reviewID: String, mapping: [String: ConnorJSONValue], offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try csvIdentityMappingPreviewCore(bookID: bookID,reviewID: reviewID,mapping: mapping,offset: offset,limit: limit,allRows: false)
    }
    func csvIdentityMappingPreviewCore(bookID: String, reviewID: String, mapping: [String: ConnorJSONValue], offset: Int, limit: Int, allRows: Bool) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard let book = try store.get(collection: "finance_books",id: bookID) else { throw AccountLedgerError.invalid("找不到账本。") }; let review = try csvReviewPreview(bookID: bookID,id: reviewID,offset: 0,limit: 1)
            guard case let .object(root)? = review["review"] else { throw AccountLedgerError.invalid("核对快照尚未到达。") }
            let sources = try store.list(collection: "finance_sources",bookID: bookID); let accounts = try store.list(collection: "finance_accounts",bookID: bookID); let transactions = try store.list(collection: "finance_transactions",bookID: bookID); let batches = try store.list(collection: "finance_batches",bookID: bookID); let actual = try store.conflicts(bookID: bookID)
            let facts = try AccountLedgerCSVWithdrawalAdmission.facts(book: bookID,accounts: accounts,transactions: transactions,batches: batches,sources: sources,actual: actual); let pending = try AccountLedgerProjection.pending(book: bookID,accounts: accounts,transactions: transactions,conflicts: actual + facts); let withdrawal = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: bookID,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: actual)
            let draft = try store.get(collection: "finance_batches",id: AccountLedgerContract.text(root,"draftId")); let occupied = try store.sourceIdentityOccupancyIDs()
            return try AccountLedgerCSVIdentityMapping.preview(.init(book: book,review: review,draft: draft,sources: sources,transactions: transactions,pending: pending,compensated: withdrawal.compensatedTransactions,conflicts: actual,occupied: occupied),config: mapping,offset: offset,limit: limit,allRows: allRows)
        } }
    }
}
