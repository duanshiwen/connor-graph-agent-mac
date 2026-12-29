import Foundation

/// Ordinary raw import drafts never create financial postings.
enum AccountLedgerImportDraft {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ value: Record, _ key: String) -> String { AccountLedgerContract.text(value,key) }
    private static func draftID(_ value: String) -> Bool { value.range(of: #"^import_draft_[0-9a-f]{24}$"#,options: .regularExpression) != nil }
    static func integer(_ value: Record, _ key: String) -> Int? { guard case let .number(n)? = value[key] else { return nil }; return Int(exactly: n) }
    static func isDraft(collection: String, value: Record) -> Bool { collection == "finance_batches" && text(value,"kind") == "csv_draft" || collection == "finance_sources" && text(value,"kind") == "csv_row" }
    static func equal(collection: String, _ a: Record, _ b: Record) throws -> Bool {
        guard AccountLedgerBudgetAlertNotice.isNotice(collection: collection,value: a) || AccountLedgerBudgetAlertNotice.isNotice(collection: collection,value: b) || isDraft(collection: collection,value: a) || isDraft(collection: collection,value: b) || AccountLedgerCSVReview.isReview(collection: collection,value: a) || AccountLedgerCSVReview.isReview(collection: collection,value: b) || AccountLedgerCSVBatch.isManifest(collection: collection,value: a) || AccountLedgerCSVBatch.isManifest(collection: collection,value: b) || collection == "finance_transactions" && (AccountLedgerCSVBatch.isImported(a) || AccountLedgerCSVBatch.isImported(b)) else { return a == b }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        // Data equality retains literal UTF-8; Swift String equality folds canonical equivalents.
        return try encoder.encode(a) == encoder.encode(b)
    }
    static func strings(_ value: Record, _ field: String) throws -> [String] {
        guard case let .array(array)? = value[field], (1...256).contains(array.count) else { throw AccountLedgerError.invalid("导入列数无效。") }
        let strings = try array.map { item -> String in
            guard case let .string(s) = item, !s.contains("\0"), s.utf8.count <= 64 * 1024 else { throw AccountLedgerError.invalid("导入单元格须为文本，不含无效字符，且不超过 64 KiB。") }; return s
        }
        guard 16384 + strings.reduce(0,{ $0 + 6 * $1.utf16.count }) <= 512 * 1024 else { throw AccountLedgerError.invalid("该条来源太大，无法保存为可同步候选；请拆分较长列。") }
        return strings
    }
    static func validate(collection: String, value: Record) throws {
        guard isDraft(collection: collection,value: value) else { return }
        if collection == "finance_batches" {
            let name = text(value,"sourceName"); let headers = try strings(value,"headers")
            guard draftID(text(value,"id")), text(value,"state") == "draft", text(value,"sourceType") == "delimited_text", text(value,"originalAvailability") == "not_saved", !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ![".",".."].contains(name), !name.contains("/"), !name.contains("\\"), name.utf8.count <= 1024, text(value,"textSha256").range(of: #"^[0-9a-f]{64}$"#,options: .regularExpression) != nil, [",",";","\t"].contains(text(value,"delimiter")), let count = integer(value,"rowCount"), (0...100000).contains(count), headers.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }), Set(headers.map { Data($0.utf8) }).count == headers.count else { throw AccountLedgerError.invalid("导入草稿字段、表头或文件名无效；请只提供原文件名。") }
        } else {
            let batch = text(value,"batchId"); _ = try strings(value,"cells")
            guard draftID(batch), let index = integer(value,"rowIndex"), (1...100000).contains(index), let line = integer(value,"startLine"), (2...20971521).contains(line), text(value,"id") == "import_row_" + String(batch.dropFirst(13)) + "_" + String(index), value["parseError"] == nil || value["parseError"] == .null || text(value,"parseError") == "column_count" else { throw AccountLedgerError.invalid("导入原始行标识或来源行号无效。") }
        }
    }
    static func checkWrite(collection: String, value: Record, old: Record?, deleted: Bool, batch: Record?) throws {
        guard isDraft(collection: collection,value: value) || old.map({ isDraft(collection: collection,value: $0) }) == true else { return }
        guard old == nil, !deleted else { throw AccountLedgerError.invalid("导入原始草稿保留不改写；字段映射和确认使用独立记录。") }
        if collection == "finance_sources" {
            guard let batch, isDraft(collection: "finance_batches",value: batch), text(batch,"bookId") == text(value,"bookId"), let row = integer(value,"rowIndex"), let count = integer(batch,"rowCount"), row <= count else { throw AccountLedgerError.invalid("导入原始行不属于有效草稿。") }
            let cells = try strings(value,"cells"); let headers = try strings(batch,"headers")
            guard (cells.count != headers.count) == (text(value,"parseError") == "column_count") else { throw AccountLedgerError.invalid("导入原始行的列数错误状态不一致。") }
        }
    }
}
