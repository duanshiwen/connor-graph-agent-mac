import Foundation
import CryptoKit

/// Read-only explicit mapping. Possible duplicates stay in review; no source is merged or posted.
enum AccountLedgerCSVMapping {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record, _ key: String) -> String { AccountLedgerContract.text(v,key) }
    private static func number(_ n: Int) -> ConnorJSONValue { .number(Double(n)) }
    static func validDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8); guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45, bytes.enumerated().allSatisfy({ $0.offset == 4 || $0.offset == 7 || (48...57).contains($0.element) }), let year = Int(value.prefix(4)), year > 0, let month = Int(value.dropFirst(5).prefix(2)), (1...12).contains(month), let day = Int(value.suffix(2)) else { return false }
        let days = [31,year % 400 == 0 || year % 4 == 0 && year % 100 != 0 ? 29 : 28,31,30,31,30,31,31,30,31,30,31]; return day > 0 && day <= days[month - 1]
    }
    static func preview(book: Record, raw: Record, sources: [Record], accounts: [Record], transactions: [Record], conflicts: [Record], mapping: Record, offset: Int, limit: Int, allRows: Bool = false) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit), case let .object(draft)? = raw["draft"] else { throw AccountLedgerError.invalid("预览范围或草稿无效。") }
        let bookID = text(book,"id"); let draftID = text(draft,"id"); let headers = try AccountLedgerImportDraft.strings(draft,"headers")
        guard mapping.keys.allSatisfy({ ["dateColumn","amountColumn","noteColumn","kind","fromAccountId","toAccountId"].contains($0) }) else { throw AccountLedgerError.invalid("存在不支持的映射字段。") }
        func column(_ key: String, optional: Bool = false) throws -> Int {
            if optional && (mapping[key] == nil || mapping[key] == .null) { return -1 }
            guard let n = AccountLedgerImportDraft.integer(mapping,key), n >= (optional ? -1 : 0), n < headers.count else { throw AccountLedgerError.invalid("请选择有效的日期、金额或备注列。") }; return n
        }
        let dc = try column("dateColumn"); let ac = try column("amountColumn"); let nc = try column("noteColumn",optional: true)
        let kind = text(mapping,"kind"); let from = text(mapping,"fromAccountId"); let to = text(mapping,"toAccountId")
        guard ["expense","income","transfer","repayment"].contains(kind), from != to, let source = accounts.first(where: { text($0,"id") == from }), let target = accounts.first(where: { text($0,"id") == to }), source["archived"] != .bool(true), target["archived"] != .bool(true), AccountLedgerBusinessRules.entryAllowed(kind: kind,type: text(source,"accountType"),positive: false,account: from,book: bookID), AccountLedgerBusinessRules.entryAllowed(kind: kind,type: text(target,"accountType"),positive: true,account: to,book: bookID) else { throw AccountLedgerError.invalid("请选择当前账本未归档、适用于交易类型的不同账户。") }
        let total = AccountLedgerImportDraft.integer(draft,"rowCount")!
        let sourceRows = sources.filter { text($0,"kind") == "csv_row" && text($0,"batchId") == draftID }
        let byIndex = Dictionary(uniqueKeysWithValues: sourceRows.map { (AccountLedgerImportDraft.integer($0,"rowIndex")!,$0) })
        let blocked = conflicts.contains { text($0,"collection") == "finance_books" || text($0,"collection") == "finance_accounts" && [from,to].contains(text($0,"id")) }
        func key(_ kind: String, _ date: String, _ amount: String) -> String { kind + "|" + date + "|" + amount }
        var existing: [String: [String]] = [:]
        for tx in transactions where tx["voided"] != .bool(true) {
            guard case let .array(entries)? = tx["entries"] else { throw AccountLedgerError.invalid("流水分录缺失。") }
            var positive = Decimal(0)
            for entry in entries { guard case let .object(e) = entry else { throw AccountLedgerError.invalid("流水分录无效。") }; let n = try AccountLedgerContract.minor(text(e,"amountMinor")); if n > 0 { positive += n } }
            existing[key(text(tx,"kind"),text(tx,"businessDate"),NSDecimalNumber(decimal: positive).stringValue),default: []].append(text(tx,"id"))
        }
        var proposals: [Int: Record] = [:]; var errors: [Int: String] = [:]; var sameFile: [String: [Int]] = [:]
        let trim = CharacterSet(charactersIn: " \t")
        for row in sourceRows {
            let index = AccountLedgerImportDraft.integer(row,"rowIndex")!; if index > total { continue }
            let cells = try AccountLedgerImportDraft.strings(row,"cells")
            if row["parseError"] != nil && row["parseError"] != .null || cells.count != headers.count { errors[index] = "column_count"; continue }
            let date = cells[dc].trimmingCharacters(in: trim)
            guard date.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#,options: .regularExpression) != nil, !date.hasPrefix("0000"), validDate(date) else { errors[index] = "date_format"; continue }
            let amount: String
            do { amount = try AccountLedgerContract.parseAmount(cells[ac].trimmingCharacters(in: trim),currency: text(book,"currency")) } catch { errors[index] = "amount_format"; continue }
            if [source,target].contains(where: { !text($0,"openingDate").isEmpty && date < text($0,"openingDate") }) { errors[index] = "before_account_opening"; continue }
            proposals[index] = ["kind": .string(kind),"businessDate": .string(date),"amountMinor": .string(amount),"fromAccountId": .string(from),"toAccountId": .string(to),"note": .string(nc < 0 ? "" : cells[nc])]
            sameFile[key(kind,date,amount),default: []].append(index)
        }
        for k in Array(existing.keys) { existing[k]?.sort() }; for k in Array(sameFile.keys) { sameFile[k]?.sort() }
        var counts = ["new": 0,"linked": 0,"skip": 0,"review": 0,"error": 0]; var page: [ConnorJSONValue] = []
        for zero in 0..<total {
            let index = zero + 1; var row: Record = ["rowIndex": number(index),"sourceId": .string("import_row_" + String(draftID.dropFirst(13)) + "_" + String(index))]
            if let original = byIndex[index] { row["sourceRevisionId"] = .string(text(original,"revisionId")); row["startLine"] = original["startLine"] }
            var status = "new"; var reason = ""
            if let error = errors[index] { status = "error"; reason = error }
            else if let proposal = proposals[index] {
                row["proposal"] = .object(proposal); let k = key(kind,text(proposal,"businessDate"),text(proposal,"amountMinor")); let ids = existing[k] ?? []; let siblings = sameFile[k] ?? []
                row["candidateTransactionCount"] = number(ids.count); row["candidateTransactionIds"] = .array(ids.prefix(20).map(ConnorJSONValue.string)); row["candidateRowCount"] = number(siblings.count - 1); row["candidateRowIndices"] = .array(siblings.lazy.filter { $0 != index }.prefix(20).map(number))
                if raw["readyForMapping"] != .bool(true) { status = "review"; reason = "source_pending" }
                else if blocked { status = "review"; reason = "ledger_conflict" }
                else if !ids.isEmpty || siblings.count > 1 { status = "review"; reason = "same_day_amount" }
            } else { status = "review"; reason = "source_missing" }
            row["status"] = .string(status); if !reason.isEmpty { row["reason"] = .string(reason) }; counts[status,default: 0] += 1
            if allRows || index > offset && index <= offset + limit { page.append(.object(row)) }
        }
        var stamp = ["book:" + bookID + ":" + text(book,"revisionId"),"draft:" + draftID + ":" + text(draft,"revisionId")]
        for (prefix,values) in [("account",accounts),("transaction",transactions),("source",sourceRows)] { stamp += values.map { prefix + ":" + text($0,"id") + ":" + text($0,"revisionId") } }
        for c in conflicts { guard let version = AccountLedgerImportDraft.integer(c,"version") else { throw AccountLedgerError.invalid("同步版本无效。") }; stamp.append("conflict:" + text(c,"collection") + ":" + text(c,"id") + ":" + String(version) + AccountLedgerCSVWithdrawalAdmission.factSuffix(c)) }; stamp.sort()
        let parameters = ["csv-mapping-v1",bookID,draftID,String(dc),String(ac),String(nc),kind,from,to] + stamp
        let basis = SHA256.hash(data: Data(parameters.joined(separator: "\n").utf8)).map { String(format: "%02x",$0) }.joined()
        return ["state": .string("mapping_preview"),"bookId": .string(bookID),"draftId": .string(draftID),"draftRevisionId": .string(text(draft,"revisionId")),"mapping": .object(["dateColumn": number(dc),"amountColumn": number(ac),"noteColumn": number(nc),"kind": .string(kind),"fromAccountId": .string(from),"toAccountId": .string(to)]),"totalRowCount": number(total),"counts": .object(counts.mapValues(number)),"offset": number(offset),"limit": number(limit),"hasMore": .bool(offset + limit < total),"rows": .array(page),"basis": .string(basis),"readyForReview": raw["readyForMapping"] ?? .bool(false),"postedTransactionCount": .number(0)]
    }
}
