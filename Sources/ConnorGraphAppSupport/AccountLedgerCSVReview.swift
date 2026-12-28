import Foundation
import CryptoKit

/// Immutable decisions are ordinary sources. Saving a review never creates financial postings.
enum AccountLedgerCSVReview {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    private static func number(_ n: Int) -> ConnorJSONValue { .number(Double(n)) }
    private static func integer(_ v: Record, _ k: String, _ low: Int, _ high: Int) throws -> Int { guard let n = AccountLedgerImportDraft.integer(v,k), n >= low, n <= high else { throw AccountLedgerError.invalid("核对行号、列号或数量无效。") }; return n }
    private static func string(_ v: Record, _ k: String) throws -> String { guard let item = v[k], item != .null else { return "" }; guard case let .string(s) = item else { throw AccountLedgerError.invalid("核对文本字段须为字符串。") }; return s }
    private static func object(_ v: Record, _ k: String) throws -> Record { guard case let .object(o)? = v[k] else { throw AccountLedgerError.invalid("核对字段缺失。") }; return o }
    private static func id(_ s: String) -> Bool { s.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#,options: .regularExpression) != nil }
    private static func digest(_ s: String) -> Bool { s.range(of: #"^[0-9a-f]{64}$"#,options: .regularExpression) != nil }
    static func isReview(collection: String, value: Record?) -> Bool { guard let value else { return false }; return collection == "finance_batches" && text(value,"kind") == "csv_review" || collection == "finance_sources" && text(value,"kind") == "csv_review_row" }
    private static func hash(_ fields: [String]) -> String { var h = SHA256(); for s in fields { h.update(data: Data((String(s.utf8.count) + ":").utf8)); h.update(data: Data(s.utf8)) }; return h.finalize().map { String(format: "%02x",$0) }.joined() }
    static func mapping(_ m: Record) throws -> Record {
        guard m.keys.allSatisfy({ ["dateColumn","amountColumn","noteColumn","kind","fromAccountId","toAccountId"].contains($0) }), ["expense","income","transfer","repayment"].contains(text(m,"kind")), id(text(m,"fromAccountId")), id(text(m,"toAccountId")), text(m,"fromAccountId") != text(m,"toAccountId") else { throw AccountLedgerError.invalid("映射类型、字段与账户无效。") }
        let nc = m["noteColumn"] == nil || m["noteColumn"] == .null ? -1 : try integer(m,"noteColumn",-1,255)
        return ["dateColumn": number(try integer(m,"dateColumn",0,255)),"amountColumn": number(try integer(m,"amountColumn",0,255)),"noteColumn": number(nc),"kind": .string(text(m,"kind")),"fromAccountId": .string(text(m,"fromAccountId")),"toAccountId": .string(text(m,"toAccountId"))]
    }
    private static func mappingFields(_ m: Record) -> [String] { ["dateColumn","amountColumn","noteColumn"].map { String(AccountLedgerImportDraft.integer(m,$0)!) } + ["kind","fromAccountId","toAccountId"].map { text(m,$0) } }
    private static func decisions(_ values: [ConnorJSONValue], total: Int = 100000) throws -> [Record] {
        guard values.count <= 100000 else { throw AccountLedgerError.invalid("核对决定超过上限。") }; var indices = Set<Int>(); var bytes = 0
        let result = try values.map { value -> Record in
            guard case let .object(d) = value, d.keys.allSatisfy({ ["rowIndex","action","note","transactionId","expectedRevisionId"].contains($0) }) else { throw AccountLedgerError.invalid("核对决定字段无效。") }
            let index = try integer(d,"rowIndex",1,total); let action = try string(d,"action"); let note = try string(d,"note"); let target = try string(d,"transactionId"); let revision = try string(d,"expectedRevisionId")
            guard indices.insert(index).inserted, ["include","skip","link"].contains(action), !note.contains("\0"), note.utf8.count <= 4096, action == "link" ? id(target) && id(revision) : target.isEmpty && revision.isEmpty, !["skip","link"].contains(action) || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AccountLedgerError.invalid("同一行只能有一份有效决定；跳过或关联须说明原因，并核对目标版本。") }
            bytes += note.utf8.count; guard bytes <= 20 * 1024 * 1024 else { throw AccountLedgerError.invalid("核对说明合计超过 20 MiB，请分批核对。") }
            return ["rowIndex": number(index),"action": .string(action),"note": .string(note),"transactionId": .string(target),"expectedRevisionId": .string(revision)]
        }; return result.sorted { AccountLedgerImportDraft.integer($0,"rowIndex")! < AccountLedgerImportDraft.integer($1,"rowIndex")! }
    }
    private static func requestDigest(book: String, draft: String, mapping: Record, basis: String, decisions: [Record]) -> String {
        var fields = ["csv-review-request-v1",book,draft,basis] + mappingFields(mapping) + [String(decisions.count)]
        for d in decisions { fields.append(String(AccountLedgerImportDraft.integer(d,"rowIndex")!)); fields += ["action","note","transactionId","expectedRevisionId"].map { text(d,$0) } }; return hash(fields)
    }
    private static func reviewDigest(_ root: Record, rows: [Record]) -> String {
        guard case let .object(m)? = root["mapping"] else { return "" }
        var fields = ["csv-review-v1",text(root,"bookId"),text(root,"draftId"),text(root,"draftRevisionId"),text(root,"sourceBasis")] + mappingFields(m) + [String(AccountLedgerImportDraft.integer(root,"rowCount")!)]
        for r in rows.sorted(by: { AccountLedgerImportDraft.integer($0,"rowIndex")! < AccountLedgerImportDraft.integer($1,"rowIndex")! }) {
            fields += [String(AccountLedgerImportDraft.integer(r,"rowIndex")!),text(r,"sourceId"),text(r,"sourceRevisionId"),String(AccountLedgerImportDraft.integer(r,"startLine")!)]
            fields += ["status","decision","decisionNote","baseStatus","baseReason","linkedTransactionId","linkedRevisionId"].map { text(r,$0) }
            if case let .object(p)? = r["proposal"] { fields.append("proposal"); fields += ["kind","businessDate","amountMinor","fromAccountId","toAccountId","note"].map { text(p,$0) } } else { fields += ["absent","","","","","",""] }
        }; return hash(fields)
    }
    private static func counts(_ rows: [Record]) -> Record { var result = ["new": 0,"linked": 0,"skip": 0,"review": 0,"error": 0]; for r in rows { result[text(r,"status"),default: 0] += 1 }; return result.mapValues(number) }
    static func validate(collection: String, value v: Record) throws {
        guard isReview(collection: collection,value: v) else { return }
        if collection == "finance_batches" {
            let m = try object(v,"mapping"); let c = try object(v,"counts"); let total = try integer(v,"rowCount",0,100000)
            guard text(v,"id").range(of: #"^import_review_[0-9a-f]{24}$"#,options: .regularExpression) != nil, text(v,"state") == "review", text(v,"draftId").range(of: #"^import_draft_[0-9a-f]{24}$"#,options: .regularExpression) != nil, id(text(v,"draftRevisionId")), ["sourceBasis","requestDigest","reviewDigest"].allSatisfy({ digest(text(v,$0)) }), m == (try mapping(m)), c.count == 5 else { throw AccountLedgerError.invalid("核对草稿字段无效。") }
            let sum = try ["new","linked","skip","review","error"].map { try integer(c,$0,0,100000) }.reduce(0,+); guard sum == total else { throw AccountLedgerError.invalid("核对分类未覆盖全部行。") }
        } else {
            for key in ["reviewId","draftId","sourceId","sourceRevisionId","status","decision","decisionNote","baseStatus","baseReason","linkedTransactionId","linkedRevisionId"] { _ = try string(v,key) }
            let index = try integer(v,"rowIndex",1,100000); _ = try integer(v,"startLine",2,20971521); let review = text(v,"reviewId"); let draft = text(v,"draftId"); let status = text(v,"status"); let note = text(v,"decisionNote"); let base = text(v,"baseStatus"); let reason = text(v,"baseReason")
            let decision = status == "new" ? "include" : status == "linked" ? "link" : status == "skip" ? "skip" : "pending"
            guard review.range(of: #"^import_review_[0-9a-f]{24}$"#,options: .regularExpression) != nil, draft.range(of: #"^import_draft_[0-9a-f]{24}$"#,options: .regularExpression) != nil, text(v,"id") == "review_row_" + String(review.dropFirst(14)) + "_" + String(index), text(v,"sourceId") == "import_row_" + String(draft.dropFirst(13)) + "_" + String(index), id(text(v,"sourceRevisionId")), ["new","linked","skip","review","error"].contains(status), text(v,"decision") == decision, !note.contains("\0"), note.utf8.count <= 4096, !["linked","skip"].contains(status) || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AccountLedgerError.invalid("核对行的标识、决定或说明无效。") }
            guard ["new","review","error"].contains(base), base != "new" || reason.isEmpty, base != "review" || ["same_day_amount","source_missing","source_pending","ledger_conflict"].contains(reason), base != "error" || ["column_count","date_format","amount_format","before_account_opening","source_structure"].contains(reason), status != "review" || base == "review", status != "error" || base == "error", !["new","linked"].contains(status) || base != "error" && (base != "review" || reason == "same_day_amount" && !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else { throw AccountLedgerError.invalid("核对决定不能掩盖原始错误或版本争议。") }
            guard status == "linked" ? id(text(v,"linkedTransactionId")) && id(text(v,"linkedRevisionId")) : (v["linkedTransactionId"] == nil || v["linkedTransactionId"] == .null) && (v["linkedRevisionId"] == nil || v["linkedRevisionId"] == .null) else { throw AccountLedgerError.invalid("关联目标版本无效。") }
            var content = ""
            if case let .object(p)? = v["proposal"] {
                let keys = ["kind","businessDate","amountMinor","fromAccountId","toAccountId","note"]
                guard Set(p.keys) == Set(keys) else { throw AccountLedgerError.invalid("拟记账字段无效。") }; for key in keys { guard case .string? = p[key] else { throw AccountLedgerError.invalid("拟记账字段须为字符串。") } }
                let n = try AccountLedgerContract.minor(text(p,"amountMinor")); guard n > 0, ["expense","income","transfer","repayment"].contains(text(p,"kind")), AccountLedgerCSVMapping.validDate(text(p,"businessDate")), id(text(p,"fromAccountId")), id(text(p,"toAccountId")) else { throw AccountLedgerError.invalid("拟记账金额、日期或账户无效。") }; content = text(p,"note")
            } else { guard v["proposal"] == nil || v["proposal"] == .null, !["new","linked"].contains(status) else { throw AccountLedgerError.invalid("新增或关联必须保留拟记账依据。") } }
            guard !content.contains("\0"), content.utf8.count <= 64 * 1024, 16384 + 6 * (note.utf16.count + content.utf16.count) <= 512 * 1024 else { throw AccountLedgerError.invalid("核对记录超过可同步上限。") }
        }
    }
    static func checkWrite(collection: String, value: Record, old: Record?, deleted: Bool, root: Record?, source: Record?) throws {
        guard isReview(collection: collection,value: value) || isReview(collection: collection,value: old) else { return }
        guard old == nil, !deleted else { throw AccountLedgerError.invalid("已保存的核对快照保留不改写；调整决定请另存新快照。") }
        if collection == "finance_sources" { guard let root, let source, isReview(collection: "finance_batches",value: root), text(root,"bookId") == text(value,"bookId"), text(root,"draftId") == text(value,"draftId"), try integer(value,"rowIndex",1,100000) <= integer(root,"rowCount",0,100000), text(source,"kind") == "csv_row", text(source,"bookId") == text(value,"bookId"), text(source,"revisionId") == text(value,"sourceRevisionId"), source["startLine"] == value["startLine"] else { throw AccountLedgerError.invalid("核对决定不属于当前原始行版本。") } }
    }
    static func save(service: AccountLedgerService, bookID: String, draftID: String, config: Record, basis: String, input: [ConnorJSONValue], requestID: String) throws -> Record {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.count <= 128 else { throw AccountLedgerError.invalid("缺少稳定请求标识。") }
        let store = service.store; let m = try mapping(config); let choices = try decisions(input); let requestHash = requestDigest(book: bookID,draft: draftID,mapping: m,basis: basis,decisions: choices); let suffix = SHA256.hash(data: Data(requestID.utf8)).prefix(12).map { String(format: "%02x",$0) }.joined(); let id = "import_review_" + suffix
        return try store.transaction {
            guard let book = try store.get(collection: "finance_books",id: bookID) else { throw AccountLedgerError.invalid("找不到账本。") }
            if let old = try store.get(collection: "finance_batches",id: id) { guard isReview(collection: "finance_batches",value: old), text(old,"requestDigest") == requestHash else { throw AccountLedgerError.invalid("请求内容已变化，请使用新的请求标识。") }; return old }
            let raw = try service.importDraftPreview(bookID: bookID,id: draftID); let sources = try store.list(collection: "finance_sources",bookID: bookID); let accounts = try store.list(collection: "finance_accounts",bookID: bookID); let transactions = try store.list(collection: "finance_transactions",bookID: bookID); let conflicts = try store.projectionConflicts(bookID: bookID)
            let preview = try AccountLedgerCSVMapping.preview(book: book,raw: raw,sources: sources,accounts: accounts,transactions: transactions,conflicts: conflicts,mapping: m,offset: 0,limit: 100,allRows: true)
            guard text(preview,"basis") == basis, preview["readyForReview"] == .bool(true), case let .array(values)? = preview["rows"] else { throw AccountLedgerError.invalid("来源或账务已变化、尚未齐备或有来源争议，请重新预览。") }
            let total = try integer(preview,"totalRowCount",0,100000); _ = try decisions(input,total: total); let byIndex = Dictionary(uniqueKeysWithValues: choices.map { (AccountLedgerImportDraft.integer($0,"rowIndex")!,$0) }); var members: [Record] = []
            for item in values {
                guard case let .object(row) = item else { throw AccountLedgerError.invalid("映射行无效。") }; let index = try integer(row,"rowIndex",1,total); var status = text(row,"status"); let reason = text(row,"reason"); var note = ""; var target = ""; var revision = ""
                if let d = byIndex[index] {
                    let action = text(d,"action"); note = text(d,"note")
                    if action == "skip" { status = "skip" } else {
                        guard status != "error", status != "review" || reason == "same_day_amount", case let .object(p)? = row["proposal"], status != "review" || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AccountLedgerError.invalid("错误或版本待核对行不能新增或关联；保留同日同额行须说明依据。") }
                        status = action == "include" ? "new" : "linked"
                        if action == "link" {
                            target = text(d,"transactionId"); revision = text(d,"expectedRevisionId")
                            guard let tx = transactions.first(where: { text($0,"id") == target }), case let .array(entries)? = tx["entries"] else { throw AccountLedgerError.invalid("找不到同账本关联流水。") }
                            var positive = Decimal(0); var accountIDs = Set<String>(); for entry in entries { guard case let .object(e) = entry else { throw AccountLedgerError.invalid("关联分录无效。") }; let n = try AccountLedgerContract.minor(text(e,"amountMinor")); if n > 0 { positive += n }; accountIDs.insert(text(e,"accountId")) }
                            guard text(tx,"bookId") == bookID, text(tx,"revisionId") == revision, tx["voided"] != .bool(true), text(tx,"kind") == text(p,"kind"), text(tx,"businessDate") == text(p,"businessDate"), NSDecimalNumber(decimal: positive).stringValue == text(p,"amountMinor"), !conflicts.contains(where: { text($0,"collection") == "finance_books" || text($0,"collection") == "finance_transactions" && text($0,"id") == target || text($0,"collection") == "finance_accounts" && accountIDs.contains(text($0,"id")) }) else { throw AccountLedgerError.invalid("关联流水已变化、金额日期不符或版本待核对。") }
                        }
                    }
                }
                var member = AccountLedgerContract.newRecord(id: "review_row_" + suffix + "_" + String(index),bookID: bookID); member["revisionId"] = .string("rev_review_row_" + suffix + "_" + String(index)); member["kind"] = .string("csv_review_row"); member["reviewId"] = .string(id); member["draftId"] = .string(draftID); member["rowIndex"] = number(index); member["startLine"] = row["startLine"]; member["sourceId"] = row["sourceId"]; member["sourceRevisionId"] = row["sourceRevisionId"]; member["status"] = .string(status); member["decision"] = .string(status == "new" ? "include" : status == "linked" ? "link" : status == "skip" ? "skip" : "pending"); member["decisionNote"] = .string(note); member["baseStatus"] = row["status"]; member["baseReason"] = .string(reason); member["proposal"] = row["proposal"]; if !target.isEmpty { member["linkedTransactionId"] = .string(target); member["linkedRevisionId"] = .string(revision) }; try AccountLedgerContract.validate(collection: "finance_sources",value: member); members.append(member)
            }
            let recorded = ISO8601DateFormatter(); recorded.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; recorded.timeZone = TimeZone(secondsFromGMT: 0)
            var root = AccountLedgerContract.newRecord(id: id,bookID: bookID); root["revisionId"] = .string("rev_review_" + suffix); root["kind"] = .string("csv_review"); root["state"] = .string("review"); root["recordedAt"] = .string(recorded.string(from: Date())); root["draftId"] = .string(draftID); root["draftRevisionId"] = preview["draftRevisionId"]; root["mapping"] = .object(m); root["sourceBasis"] = .string(basis); root["requestDigest"] = .string(requestHash); root["rowCount"] = number(total); root["counts"] = .object(counts(members)); root["reviewDigest"] = .string(reviewDigest(root,rows: members)); try AccountLedgerContract.validate(collection: "finance_batches",value: root)
            try store.save(collection: "finance_batches",value: root,requestID: requestID); for member in members { try store.save(collection: "finance_sources",value: member,requestID: "review_row_request_" + suffix + "_" + String(AccountLedgerImportDraft.integer(member,"rowIndex")!)) }; return root
        }
    }
    static func prepare(service: AccountLedgerService, bookID: String, id: String, expectedRevision: String) throws -> Record {
        let store = service.store
        return try store.transaction {
            let current = try preview(service: service,bookID: bookID,id: id,offset: 0,limit: 1); let root = try object(current,"review")
            guard current["complete"] == .bool(true), current["isCurrentBasis"] == .bool(true), text(root,"revisionId") == expectedRevision, let draft = try store.get(collection: "finance_batches",id: text(root,"draftId")) else { throw AccountLedgerError.invalid("核对或账务已变化，请重新读取或预览。") }
            let mapping = try object(root,"mapping"); let mapped = try service.previewCSVMapping(bookID: bookID,id: text(draft,"id"),mapping: mapping)
            guard text(mapped,"basis") == text(root,"sourceBasis") else { throw AccountLedgerError.invalid("账务已变化，请重新预览。") }
            var choices: [ConnorJSONValue] = []
            for row in try store.list(collection: "finance_sources",bookID: bookID) where text(row,"kind") == "csv_review_row" && text(row,"reviewId") == id {
                let action = text(row,"decision"); if action == "pending" || action == "include" && text(row,"baseStatus") == "new" && text(row,"decisionNote").isEmpty { continue }
                var d: Record = ["rowIndex": row["rowIndex"]!,"action": .string(action),"note": .string(text(row,"decisionNote"))]; if action == "link" { d["transactionId"] = row["linkedTransactionId"]; d["expectedRevisionId"] = row["linkedRevisionId"] }; choices.append(.object(d))
            }
            return ["draft": .object(draft),"mapping": .object(mapping),"preview": .object(mapped),"decisions": .array(choices)]
        }
    }
    static func preview(service: AccountLedgerService, bookID: String, id: String, offset: Int, limit: Int) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit) else { throw AccountLedgerError.invalid("预览分页范围无效。") }; let store = service.store
        return try store.transaction {
            guard try store.get(collection: "finance_books",id: bookID) != nil, let root = try store.get(collection: "finance_batches",id: id), isReview(collection: "finance_batches",value: root), text(root,"bookId") == bookID else { throw AccountLedgerError.invalid("请选择当前账本的核对快照。") }
            let rows = try store.list(collection: "finance_sources",bookID: bookID).filter { text($0,"kind") == "csv_review_row" && text($0,"reviewId") == id }.sorted { AccountLedgerImportDraft.integer($0,"rowIndex")! < AccountLedgerImportDraft.integer($1,"rowIndex")! }; let total = try integer(root,"rowCount",0,100000); let ids = Set(rows.map { text($0,"id") })
            let conflicts = try store.conflicts(bookID: bookID).filter { text($0,"collection") == "finance_books" || text($0,"collection") == "finance_batches" && text($0,"id") == id || text($0,"collection") == "finance_sources" && ids.contains(text($0,"id")) }
            let rootCounts = try object(root,"counts")
            let complete = rows.count == total && rows.enumerated().allSatisfy { AccountLedgerImportDraft.integer($0.element,"rowIndex") == $0.offset + 1 && text($0.element,"draftId") == text(root,"draftId") } && conflicts.isEmpty && counts(rows) == rootCounts && reviewDigest(root,rows: rows) == text(root,"reviewDigest")
            var currentBasis: String? = nil; var staleReason = ""
            do { currentBasis = text(try service.previewCSVMapping(bookID: bookID,id: text(root,"draftId"),mapping: object(root,"mapping"),offset: 0,limit: 1),"basis") } catch { staleReason = error.localizedDescription }
            return ["review": .object(root),"state": .string("review"),"complete": .bool(complete),"receivedRowCount": number(rows.count),"missingRowCount": number(max(0,total - rows.count)),"isCurrentBasis": .bool(currentBasis == text(root,"sourceBasis")),"currentBasis": currentBasis.map(ConnorJSONValue.string) ?? .null,"staleReason": .string(staleReason),"offset": number(offset),"limit": number(limit),"hasMore": .bool(offset + limit < rows.count),"rows": .array(rows.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"conflicts": .array(conflicts.map(ConnorJSONValue.object)),"postedTransactionCount": number(0)]
        }
    }
}
