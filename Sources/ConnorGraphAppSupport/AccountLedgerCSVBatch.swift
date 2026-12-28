import Foundation
import CryptoKit

/// Ordinary immutable batch evidence. Incomplete batches contribute none of their new postings.
enum AccountLedgerCSVBatch {
    typealias Record = [String: ConnorJSONValue]
    struct Plan { let root: Record; let members: [Record]; let bindings: [Record]; let transactions: [Record] }
    struct Admission { let readyBatches: Set<String>; let pendingTransactions: Set<String> }
    private static func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    private static func field(_ v: Record, _ k: String) throws -> String { guard let item = v[k], item != .null else { return "" }; guard case let .string(s) = item else { throw AccountLedgerError.invalid("批次文本字段须为字符串。") }; return s }
    private static func object(_ v: Record, _ k: String) -> Record? { if case let .object(o)? = v[k] { return o }; return nil }
    private static func number(_ n: Int) -> ConnorJSONValue { .number(Double(n)) }
    private static func integer(_ v: Record, _ k: String, _ low: Int, _ high: Int) throws -> Int { guard let n = AccountLedgerImportDraft.integer(v,k), (low...high).contains(n) else { throw AccountLedgerError.invalid("批次版本、行号或数量无效。") }; return n }
    private static func index(_ v: Record) -> Int { AccountLedgerImportDraft.integer(v,"rowIndex") ?? 0 }
    private static func id(_ s: String) -> Bool { let b = Array(s.utf8); return (1...128).contains(b.count) && b.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } }
    private static func hex(_ s: String, _ count: Int = 64) -> Bool { s.utf8.count == count && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func tag(_ s: String, _ prefix: String) -> Bool { s.hasPrefix(prefix) && s.utf8.count == prefix.utf8.count + 24 && hex(String(s.dropFirst(prefix.count)),24) }
    private static func hash(_ fields: [String]) -> String { var h = SHA256(); for s in fields { h.update(data: Data((String(s.utf8.count) + ":").utf8)); h.update(data: Data(s.utf8)) }; return h.finalize().map { String(format: "%02x",$0) }.joined() }
    private static func same(_ a: Record, _ b: Record) throws -> Bool { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(a) == encoder.encode(b) }
    static func timestamp(_ s: String) -> Bool {
        let b = Array(s.utf8); guard b.count == 24, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58, b[19] == 46, b[23] == 90, b.enumerated().allSatisfy({ [4,7,10,13,16,19,23].contains($0.offset) || (48...57).contains($0.element) }), AccountLedgerCSVMapping.validDate(String(decoding: b.prefix(10),as: UTF8.self)), let hour = Int(String(decoding: b[11..<13],as: UTF8.self)), let minute = Int(String(decoding: b[14..<16],as: UTF8.self)), let second = Int(String(decoding: b[17..<19],as: UTF8.self)) else { return false }; return hour <= 23 && minute <= 59 && second <= 59
    }
    private static func isKind(_ collection: String, _ v: Record?, _ kind: String) -> Bool { guard let v else { return false }; return (collection == "finance_batches" && kind == "csv_commit" || collection == "finance_sources" && ["csv_commit_row","csv_binding"].contains(kind)) && text(v,"kind") == kind }
    static func isManifest(collection: String, value: Record?) -> Bool { isKind(collection,value,"csv_commit") || isKind(collection,value,"csv_commit_row") || isKind(collection,value,"csv_binding") }
    static func isImported(_ v: Record?) -> Bool { guard let v else { return false }; return text(v,"id").hasPrefix("import_tx_") || text(v,"id").hasPrefix("external_tx_") || ["importVersion","importBatchId","importRowId","importRevisionId","importIdentityKey"].contains(where: { v[$0] != nil }) }
    static func fileRowKey(book: String, sha: String, delimiter: String, row: Int) -> String { hash(["csv-file-row-v1",book,sha,delimiter,String(row)]) }
    static func requestDigest(_ root: Record) -> String { hash(["csv-commit-request-v1"] + ["bookId","reviewId","reviewRevisionId","reviewDigest","commitBasis"].map { text(root,$0) }) }
    private static func counts(_ rows: [Record]) -> Record { var result = ["new": 0,"linked": 0,"skip": 0,"review": 0,"error": 0]; for r in rows { result[text(r,"status"),default: 0] += 1 }; return result.mapValues(number) }
    static func manifestDigest(_ root: Record, rows: [Record]) throws -> String {
        if AccountLedgerCSVIdentityBatch.isVersion2(collection: "finance_batches",value: root) { return try AccountLedgerCSVIdentityBatch.manifestDigest(root,members: rows) }
        guard tag(text(root,"id"),"import_batch_") else { throw AccountLedgerError.invalid("正式批次标识无效。") }; let suffix = String(text(root,"id").dropFirst(13))
        var fields = ["csv-commit-manifest-v1",text(root,"bookId"),text(root,"id"),"rev_import_batch_" + suffix] + ["reviewId","reviewRevisionId","reviewDigest","draftId","draftRevisionId","textSha256","delimiter","sourceBasis","commitBasis"].map { text(root,$0) }; fields.append(String(try integer(root,"rowCount",0,100000)))
        for row in rows.sorted(by: { index($0) < index($1) }) {
            fields += [String(try integer(row,"rowIndex",1,100000)),String(try integer(row,"startLine",2,20971521))]; fields += ["sourceId","sourceRevisionId","status","decisionNote","fileRowKey","bindingId","transactionId","initialRevisionId"].map { text(row,$0) }; let p = object(row,"proposal"); fields.append(p == nil ? "absent" : "proposal"); fields += ["kind","businessDate","amountMinor","fromAccountId","toAccountId","note"].map { text(p ?? [:],$0) }
        }; return hash(fields)
    }
    static func proposal(_ v: Record, required: Bool) throws {
        guard let p = object(v,"proposal") else { guard !required, v["proposal"] == nil || v["proposal"] == .null else { throw AccountLedgerError.invalid("正式新增或关联须有拟记账依据。") }; return }
        guard p.count == 6, ["kind","businessDate","amountMinor","fromAccountId","toAccountId","note"].allSatisfy({ if case .string? = p[$0] { return true }; return false }), ["expense","income","transfer","repayment"].contains(text(p,"kind")), AccountLedgerCSVMapping.validDate(text(p,"businessDate")), try AccountLedgerContract.minor(text(p,"amountMinor")) > 0, id(text(p,"fromAccountId")), id(text(p,"toAccountId")), text(p,"fromAccountId") != text(p,"toAccountId") else { throw AccountLedgerError.invalid("批次拟记账内容无效。") }
        let note = text(p,"note"); guard !note.contains("\0"), note.utf8.count <= 64 * 1024 else { throw AccountLedgerError.invalid("批次原始备注含无效字符或超过上限。") }
    }
    static func validate(collection: String, value v: Record) throws {
        if AccountLedgerCSVIdentityBatch.isVersion2(collection: collection,value: v) { try AccountLedgerCSVIdentityBatch.validate(collection: collection,value: v); return }
        if isManifest(collection: collection,value: v) || collection == "finance_transactions" && isImported(v) {
            _ = try integer(v,"schemaVersion",2,2); guard ["id","bookId","revisionId"].allSatisfy({ id(text(v,$0)) }), v["parentRevisionId"] == nil || v["parentRevisionId"] == .null || id(text(v,"parentRevisionId")) else { throw AccountLedgerError.invalid("正式批次来源标识须为完整的ASCII标识。") }
        }
        if collection == "finance_transactions", isImported(v) {
            guard tag(text(v,"id"),"import_tx_"), try integer(v,"importVersion",1,1) == 1, tag(text(v,"importBatchId"),"import_batch_"), ["expense","income","transfer","repayment"].contains(text(v,"kind")) else { throw AccountLedgerError.invalid("导入流水协议或来源无效。") }; let suffix = String(text(v,"importBatchId").dropFirst(13)); let prefix = "commit_row_" + suffix + "_"; let source = text(v,"importRowId")
            guard source.hasPrefix(prefix), let row = Int(source.dropFirst(prefix.count)), (1...100000).contains(row), source == prefix + String(row), text(v,"importRevisionId") == "rev_import_tx_" + suffix + "_" + String(row) else { throw AccountLedgerError.invalid("导入流水首次来源标识无效。") }
            let note = try field(v,"note"); guard !note.contains("\0"), note.utf8.count <= 64 * 1024 else { throw AccountLedgerError.invalid("导入流水备注超过同步上限。") }; return
        }
        guard isManifest(collection: collection,value: v) else { return }; _ = try integer(v,"commitVersion",1,1)
        if isKind(collection,v,"csv_commit") {
            let name = try field(v,"sourceName"); guard tag(text(v,"id"),"import_batch_"), text(v,"state") == "committed", tag(text(v,"reviewId"),"import_review_"), tag(text(v,"draftId"),"import_draft_"), id(text(v,"reviewRevisionId")), id(text(v,"draftRevisionId")), ["reviewDigest","textSha256","sourceBasis","commitBasis","requestDigest","manifestDigest"].allSatisfy({ hex(text(v,$0)) }), [",",";","\t"].contains(text(v,"delimiter")), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ![".",".."].contains(name), !name.contains("\0"), !name.contains("/"), !name.contains("\\"), name.utf8.count <= 1024, timestamp(text(v,"recordedAt")), let c = object(v,"counts"), c.count == 5, requestDigest(v) == text(v,"requestDigest") else { throw AccountLedgerError.invalid("正式批次根字段无效。") }
            let sum = try ["new","linked","skip","review","error"].map { try integer(c,$0,0,100000) }.reduce(0,+); guard sum == (try integer(v,"rowCount",0,100000)), try integer(c,"review",0,0) == 0, try integer(c,"error",0,0) == 0 else { throw AccountLedgerError.invalid("正式批次必须处置全部行。") }
        } else {
            let batch = text(v,"batchId"); let row = try integer(v,"rowIndex",1,100000); guard tag(batch,"import_batch_"), hex(text(v,"fileRowKey")) else { throw AccountLedgerError.invalid("正式来源的批次或文件行身份无效。") }; let tail = String(batch.dropFirst(13)) + "_" + String(row)
            if isKind(collection,v,"csv_binding") {
                guard text(v,"id") == "import_binding_" + String(text(v,"fileRowKey").prefix(24)), text(v,"memberId") == "commit_row_" + tail, id(text(v,"transactionId")), id(text(v,"initialRevisionId")), hex(text(v,"textSha256")), [",",";","\t"].contains(text(v,"delimiter")), fileRowKey(book: text(v,"bookId"),sha: text(v,"textSha256"),delimiter: text(v,"delimiter"),row: row) == text(v,"fileRowKey") else { throw AccountLedgerError.invalid("文件行绑定字段无效。") }
            } else {
                let status = text(v,"status"); let note = try field(v,"decisionNote"); _ = try integer(v,"startLine",2,20971521); let source = text(v,"sourceId"); let ending = "_" + String(row)
                guard text(v,"id") == "commit_row_" + tail, source.hasSuffix(ending), tag(String(source.dropLast(ending.count)),"import_row_"), id(text(v,"sourceRevisionId")), ["new","linked","skip"].contains(status), !note.contains("\0"), note.utf8.count <= 4096, !["linked","skip"].contains(status) || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AccountLedgerError.invalid("正式批次成员字段无效。") }
                try proposal(v,required: status != "skip"); guard 16384 + 6 * (note.utf16.count + text(object(v,"proposal") ?? [:],"note").utf16.count) <= 512 * 1024 else { throw AccountLedgerError.invalid("正式成员超过同步上限。") }
                if status == "skip" { guard ["bindingId","transactionId","initialRevisionId"].allSatisfy({ v[$0] == nil || v[$0] == .null }) else { throw AccountLedgerError.invalid("跳过行不能绑定流水。") } }
                else { guard text(v,"bindingId") == "import_binding_" + String(text(v,"fileRowKey").prefix(24)), id(text(v,"transactionId")), id(text(v,"initialRevisionId")), status != "new" || text(v,"transactionId") == "import_tx_" + String(text(v,"fileRowKey").prefix(24)) && text(v,"initialRevisionId") == "rev_import_tx_" + tail else { throw AccountLedgerError.invalid("正式成员流水引用无效。") } }
            }
        }
    }
    static func initialTransaction(_ member: Record) throws -> Record {
        if AccountLedgerCSVIdentityBatch.isVersion2(collection: "finance_sources",value: member) { return try AccountLedgerCSVIdentityBatch.initialTransaction(member) }
        guard let p = object(member,"proposal") else { throw AccountLedgerError.invalid("拟记账依据缺失。") }; let n = text(p,"amountMinor")
        return ["schemaVersion": .number(2),"id": .string(text(member,"transactionId")),"bookId": .string(text(member,"bookId")),"revisionId": .string(text(member,"initialRevisionId")),"kind": .string(text(p,"kind")),"businessDate": .string(text(p,"businessDate")),"note": .string(text(p,"note")),"entries": .array([.object(["accountId": .string(text(p,"fromAccountId")),"amountMinor": .string("-" + n)]),.object(["accountId": .string(text(p,"toAccountId")),"amountMinor": .string(n)])]),"importVersion": .number(1),"importBatchId": .string(text(member,"batchId")),"importRowId": .string(text(member,"id")),"importRevisionId": .string(text(member,"initialRevisionId"))]
    }
    static func build(book: Record, review: Record, draft: Record, rows: [Record], commitBasis: String, requestID: String, recordedAt: String? = nil) throws -> Plan {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 128, hex(commitBasis) else { throw AccountLedgerError.invalid("缺少稳定请求或入账影响依据。") }; let suffix = SHA256.hash(data: Data(requestID.utf8)).prefix(12).map { String(format: "%02x",$0) }.joined(); let bookID = text(book,"id"); let id = "import_batch_" + suffix
        guard text(review,"bookId") == bookID, text(draft,"bookId") == bookID, text(review,"draftId") == text(draft,"id"), text(review,"draftRevisionId") == text(draft,"revisionId") else { throw AccountLedgerError.invalid("核对与原始草稿不属于同一版本。") }; var members: [Record] = []; var bindings: [Record] = []; var transactions: [Record] = []
        for row in rows.sorted(by: { index($0) < index($1) }) {
            let i = try integer(row,"rowIndex",1,100000); let tail = suffix + "_" + String(i); let key = fileRowKey(book: bookID,sha: text(draft,"textSha256"),delimiter: text(draft,"delimiter"),row: i)
            var member = AccountLedgerContract.newRecord(id: "commit_row_" + tail,bookID: bookID); member["revisionId"] = .string("rev_commit_row_" + tail); member["kind"] = .string("csv_commit_row"); member["commitVersion"] = .number(1); member["batchId"] = .string(id); member["rowIndex"] = number(i); member["startLine"] = row["startLine"]; for k in ["sourceId","sourceRevisionId","status","decisionNote"] { member[k] = .string(text(row,k)) }; member["fileRowKey"] = .string(key); member["proposal"] = row["proposal"]
            if ["new","linked"].contains(text(row,"status")) {
                let fresh = text(row,"status") == "new"; member["bindingId"] = .string("import_binding_" + String(key.prefix(24))); member["transactionId"] = .string(fresh ? "import_tx_" + String(key.prefix(24)) : text(row,"linkedTransactionId")); member["initialRevisionId"] = .string(fresh ? "rev_import_tx_" + tail : text(row,"linkedRevisionId"))
                var binding = AccountLedgerContract.newRecord(id: text(member,"bindingId"),bookID: bookID); binding["revisionId"] = .string("rev_import_binding_" + tail); binding["kind"] = .string("csv_binding"); binding["commitVersion"] = .number(1); binding["batchId"] = .string(id); binding["memberId"] = member["id"]; for k in ["transactionId","initialRevisionId","fileRowKey"] { binding[k] = member[k] }; for k in ["textSha256","delimiter"] { binding[k] = .string(text(draft,k)) }; binding["rowIndex"] = number(i); try validate(collection: "finance_sources",value: binding); bindings.append(binding)
                if fresh { let tx = try initialTransaction(member); try AccountLedgerContract.validate(collection: "finance_transactions",value: tx); transactions.append(tx) }
            }; try validate(collection: "finance_sources",value: member); members.append(member)
        }
        let total = try integer(review,"rowCount",0,100000); guard members.count == total, members.enumerated().allSatisfy({ index($0.element) == $0.offset + 1 && text($0.element,"sourceId") == "import_row_" + String(text(draft,"id").dropFirst(13)) + "_" + String($0.offset + 1) }) else { throw AccountLedgerError.invalid("正式成员未覆盖全部原始行。") }
        let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        var root = AccountLedgerContract.newRecord(id: id,bookID: bookID); root["revisionId"] = .string("rev_import_batch_" + suffix); root["kind"] = .string("csv_commit"); root["state"] = .string("committed"); root["commitVersion"] = .number(1); root["recordedAt"] = .string(recordedAt ?? formatter.string(from: Date())); root["reviewId"] = .string(text(review,"id")); root["reviewRevisionId"] = .string(text(review,"revisionId")); for k in ["reviewDigest","sourceBasis"] { root[k] = .string(text(review,k)) }; root["draftId"] = .string(text(draft,"id")); root["draftRevisionId"] = .string(text(draft,"revisionId")); for k in ["sourceName","textSha256","delimiter"] { root[k] = .string(text(draft,k)) }; root["commitBasis"] = .string(commitBasis); root["requestDigest"] = .string(requestDigest(root)); root["rowCount"] = number(total); root["counts"] = .object(counts(members)); root["manifestDigest"] = .string(try manifestDigest(root,rows: members)); try validate(collection: "finance_batches",value: root); guard root["counts"] == review["counts"] else { throw AccountLedgerError.invalid("正式分类与核对快照不符。") }; return Plan(root: root,members: members,bindings: bindings,transactions: transactions)
    }
    static func evaluate(book: String, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record]) throws -> Admission {
        var ready = Set<String>(); let sourceMap = Dictionary(uniqueKeysWithValues: sources.map { (text($0,"id"),$0) }); let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) }); let disputes = Set(conflicts.map { text($0,"collection") + "|" + text($0,"id") }); let groups = Dictionary(grouping: sources.filter { isKind("finance_sources",$0,"csv_commit_row") },by: { text($0,"batchId") }); let dependencyPending = try AccountLedgerProjection.pending(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts)
        for root in batches where isKind("finance_batches",root,"csv_commit") && !AccountLedgerCSVIdentityBatch.isVersion2(collection: "finance_batches",value: root) {
            do {
                try validate(collection: "finance_batches",value: root); let id = text(root,"id"); let rows = (groups[id] ?? []).sorted { index($0) < index($1) }; let total = try integer(root,"rowCount",0,100000)
                guard text(root,"bookId") == book, !disputes.contains("finance_books|" + book), !disputes.contains("finance_batches|" + id), rows.count == total, rows.enumerated().allSatisfy({ index($0.element) == $0.offset + 1 }), root["counts"] == .object(counts(rows)), try manifestDigest(root,rows: rows) == text(root,"manifestDigest") else { continue }
                var valid = true
                for member in rows {
                    try validate(collection: "finance_sources",value: member); guard member["commitVersion"] == .number(1) else { valid = false; break }; let i = try integer(member,"rowIndex",1,100000); let key = fileRowKey(book: book,sha: text(root,"textSha256"),delimiter: text(root,"delimiter"),row: i)
                    guard text(member,"bookId") == book, text(member,"sourceId") == "import_row_" + String(text(root,"draftId").dropFirst(13)) + "_" + String(i), text(member,"fileRowKey") == key, !disputes.contains("finance_sources|" + text(member,"id")) else { valid = false; break }; if text(member,"status") == "skip" { continue }
                    guard let binding = sourceMap[text(member,"bindingId")], isKind("finance_sources",binding,"csv_binding"), !disputes.contains("finance_sources|" + text(binding,"id")), text(binding,"bookId") == book, text(binding,"batchId") == id, text(binding,"memberId") == text(member,"id"), ["fileRowKey","transactionId","initialRevisionId"].allSatisfy({ text(binding,$0) == text(member,$0) }), text(binding,"textSha256") == text(root,"textSha256"), text(binding,"delimiter") == text(root,"delimiter"), try integer(binding,"rowIndex",1,100000) == i else { valid = false; break }; try validate(collection: "finance_sources",value: binding); guard binding["commitVersion"] == .number(1) else { valid = false; break }
                    if text(member,"status") == "new" {
                        let target = text(member,"transactionId"); guard !dependencyPending.contains(target), !disputes.contains("finance_transactions|" + target), let tx = txMap[target], text(tx,"bookId") == book, tx["importVersion"] == .number(1), text(tx,"importBatchId") == id, text(tx,"importRowId") == text(member,"id"), text(tx,"importRevisionId") == text(member,"initialRevisionId") else { valid = false; break }
                        if text(tx,"revisionId") == text(member,"initialRevisionId"), try !same(tx,initialTransaction(member)) { valid = false; break }
                    }
                }; if valid { ready.insert(id) }
            } catch { /* Inconsistent evidence remains pending, never a partial financial effect. */ }
        }
        ready.formUnion(AccountLedgerCSVIdentityBatch.readyBatches(book: book,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts,dependencyPending: dependencyPending,legacyReady: ready))
        return Admission(readyBatches: ready,pendingTransactions: Set(transactions.filter { tx in
            guard isImported(tx) else { return false }; guard ready.contains(text(tx,"importBatchId")), let member = sourceMap[text(tx,"importRowId")] else { return true }
            return !isKind("finance_sources",member,"csv_commit_row") || text(member,"status") != "new" || text(member,"bookId") != book || text(member,"batchId") != text(tx,"importBatchId") || text(member,"transactionId") != text(tx,"id") || text(member,"initialRevisionId") != text(tx,"importRevisionId")
        }.map { text($0,"id") }))
    }
    static func checkWrite(collection: String, value v: Record, old: Record?, deleted: Bool, allowCreation: Bool = false) throws {
        if isManifest(collection: collection,value: v) || isManifest(collection: collection,value: old) { guard old == nil, !deleted, allowCreation else { throw AccountLedgerError.invalid("正式批次来源保留不可改写，必须通过完整批次确认保存。") }; return }
        guard collection == "finance_transactions", isImported(v) || isImported(old) else { return }
        guard !deleted, old != nil || allowCreation, old.map({ prior in isImported(prior) && ["bookId","importVersion","importBatchId","importRowId","importRevisionId","importIdentityKey"].allSatisfy { k in prior[k] == v[k] } }) ?? true else { throw AccountLedgerError.invalid("导入流水来源不可改写或直接删除，请保留来源后更正或撤销。") }
    }
}
