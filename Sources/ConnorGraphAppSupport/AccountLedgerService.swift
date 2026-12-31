import Foundation
import CryptoKit

public final class AccountLedgerService: @unchecked Sendable {
    @discardableResult public func withdrawCSVBatch(bookID: String, sourceID: String, expectedBasis: String, reason: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 128, !requestID.contains("\0") else { throw AccountLedgerError.invalid("缺少稳定请求标识。") }
            if let receipt = try store.csvWithdrawalReceipt(bookID: bookID,sourceID: sourceID,basis: expectedBasis,reason: reason,requestID: requestID) { return receipt }
            let preview = try previewCSVWithdrawal(bookID: bookID,id: sourceID)
            guard preview["readyForWithdrawal"] == .bool(true), text(preview,"basis") == expectedBasis else { throw AccountLedgerError.invalid("撤回依据已变化或来源未齐备，请重新预览。") }
            guard let source = try store.get(collection: "finance_batches",id: sourceID) else { throw AccountLedgerError.invalid("正式批次尚未到达。") }
            let sources = try store.list(collection: "finance_sources",bookID: bookID); let rows = sources.filter { self.text($0,"kind") == "csv_commit_row" && self.text($0,"batchId") == sourceID }
            let plan = try AccountLedgerCSVWithdrawal.build(book: book(bookID),sourceBatch: source,sourceRows: rows,transactions: store.list(collection: "finance_transactions",bookID: bookID),basis: expectedBasis,reason: reason,requestID: requestID)
            try store.insertCSVWithdrawal(plan,requestID: requestID)
            let admission = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: bookID,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID))
            guard admission.readyBatches.contains(text(plan.root,"id")) else { throw AccountLedgerError.invalid("冲销组完整性复核未通过，整批撤回已回滚。") }; return plan.root
        } }
    }
    @discardableResult public func setCSVWithdrawalActive(bookID: String, id: String, active: Bool, expectedRevisionID: String, expectedBasis: String, reason: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 128, !requestID.contains("\0") else { throw AccountLedgerError.invalid("缺少稳定请求标识。") }
            if let receipt = try store.csvWithdrawalStateReceipt(bookID: bookID,id: id,active: active,expectedRevisionID: expectedRevisionID,basis: expectedBasis,reason: reason,requestID: requestID) { return receipt }
            guard let root = try store.get(collection: "finance_batches",id: id) else { throw AccountLedgerError.invalid("撤回批次尚未到达。") }; let preview = try previewCSVWithdrawalState(bookID: bookID,id: id,active: active)
            guard text(root,"revisionId") == expectedRevisionID, preview["readyForStateChange"] == .bool(true), text(preview,"basis") == expectedBasis else { throw AccountLedgerError.invalid("撤回状态版本或依据已变化，请重新预览。") }
            let value = try AccountLedgerCSVWithdrawal.buildState(root,active: active,basis: expectedBasis,reason: reason,requestID: requestID); try store.updateCSVWithdrawalState(value,expectedRevisionID: expectedRevisionID,requestID: requestID)
            if active { let admission = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: bookID,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID)); guard admission.readyBatches.contains(id) else { throw AccountLedgerError.invalid("重新启用未通过完整性复核，操作已回滚。") } }; return value
        } }
    }
    public func csvWithdrawalView(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction { guard let root = try store.get(collection: "finance_batches",id: id) else { throw AccountLedgerError.invalid("撤回批次尚未到达。") }; return try AccountLedgerCSVWithdrawalView.preview(book: book(bookID),root: root,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID),offset: offset,limit: limit) } }
    }
    public func previewCSVWithdrawalState(bookID: String, id: String, active: Bool) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction { guard let root = try store.get(collection: "finance_batches",id: id) else { throw AccountLedgerError.invalid("撤回批次尚未到达。") }; return try AccountLedgerCSVWithdrawalState.preview(book: book(bookID),root: root,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID),active: active) } }
    }
    public func previewCSVWithdrawal(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard let root = try store.get(collection: "finance_batches",id: id) else { throw AccountLedgerError.invalid("正式批次尚未到达。") }
            return try AccountLedgerCSVWithdrawalPreview.preview(book: book(bookID),root: root,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID),offset: offset,limit: limit)
        } }
    }
    public func csvBatchPreview(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard let root = try store.get(collection: "finance_batches",id: id) else { throw AccountLedgerError.invalid("正式批次尚未到达。") }
            return try AccountLedgerCSVBatchView.preview(book: book(bookID),root: root,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID),offset: offset,limit: limit)
        } }
    }
    @discardableResult public func commitCSVReview(bookID: String, reviewID: String, expectedBasis: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 128, !requestID.contains("\0") else { throw AccountLedgerError.invalid("缺少稳定请求标识。") }
            if let receipt = try store.csvCommitReceipt(bookID: bookID,reviewID: reviewID,basis: expectedBasis,requestID: requestID) { return receipt }
            let preview = try previewCSVCommit(bookID: bookID,reviewID: reviewID)
            guard preview["readyForCommit"] == .bool(true), text(preview,"basis") == expectedBasis else { throw AccountLedgerError.invalid("来源或入账依据已变化、未齐备或待核对，请重新预览。") }
            guard let review = try store.get(collection: "finance_batches",id: reviewID), let draft = try store.get(collection: "finance_batches",id: text(review,"draftId")) else { throw AccountLedgerError.invalid("原始核对与草稿尚未齐备。") }
            let sources = try store.list(collection: "finance_sources",bookID: bookID); let rows = sources.filter { self.text($0,"kind") == "csv_review_row" && self.text($0,"reviewId") == reviewID }
            let plan = try AccountLedgerCSVBatch.build(book: book(bookID),review: review,draft: draft,rows: rows,commitBasis: expectedBasis,requestID: requestID)
            for binding in plan.bindings { guard try store.get(collection: "finance_sources",id: text(binding,"id")) == nil else { throw AccountLedgerError.invalid("该文件行已有关联或入账来源，请查询原批次，不能重复入账。") } }
            try store.insertCSVCommit(plan,requestID: requestID)
            let admission = try AccountLedgerCSVBatch.evaluate(book: bookID,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID))
            guard admission.readyBatches.contains(text(plan.root,"id")) else { throw AccountLedgerError.invalid("批次未通过完整性复核，整批入账已回滚。") }; return plan.root
        } }
    }
    public func previewCSVCommit(bookID: String, reviewID: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            let book = try self.book(bookID); let view = try csvReviewPreview(bookID: bookID,id: reviewID,offset: 0,limit: 1)
            guard case let .object(root)? = view["review"], case let .object(mapping)? = root["mapping"] else { throw AccountLedgerError.invalid("核对快照字段缺失。") }
            let sources = try store.list(collection: "finance_sources",bookID: bookID); let accounts = try store.list(collection: "finance_accounts",bookID: bookID); let transactions = try store.list(collection: "finance_transactions",bookID: bookID); let conflicts = try store.projectionConflicts(bookID: bookID)
            let rows = sources.filter { self.text($0,"kind") == "csv_review_row" && self.text($0,"reviewId") == reviewID }.sorted { (AccountLedgerImportDraft.integer($0,"rowIndex") ?? 0) < (AccountLedgerImportDraft.integer($1,"rowIndex") ?? 0) }
            var mapped: [String: ConnorJSONValue]?
            do { mapped = try AccountLedgerCSVMapping.preview(book: book,raw: importDraftPreview(bookID: bookID,id: text(root,"draftId")),sources: sources,accounts: accounts,transactions: transactions,conflicts: conflicts,mapping: mapping,offset: 0,limit: 100,allRows: true) } catch is AccountLedgerError { mapped = nil }
            return try AccountLedgerCSVCommit.preview(book: book,view: view,rows: rows,mapped: mapped,accounts: accounts,transactions: transactions,conflicts: conflicts,offset: offset,limit: limit,sources: sources,draft: store.get(collection: "finance_batches",id: text(root,"draftId")))
        } }
    }
    @discardableResult public func saveCSVReview(bookID: String, draftID: String, mapping: [String: ConnorJSONValue], expectedBasis: String, decisions: [ConnorJSONValue], requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try AccountLedgerCSVReview.save(service: self,bookID: bookID,draftID: draftID,config: mapping,basis: expectedBasis,input: decisions,requestID: requestID) }
    }
    public func prepareCSVReviewEdit(bookID: String, id: String, expectedRevisionID: String) throws -> [String: ConnorJSONValue] { try store.inContext { try AccountLedgerCSVReview.prepare(service: self,bookID: bookID,id: id,expectedRevision: expectedRevisionID) } }
    public func csvReviewPreview(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try AccountLedgerCSVReview.preview(service: self,bookID: bookID,id: id,offset: offset,limit: limit) }
    }
    public func previewCSVMapping(bookID: String, id: String, mapping: [String: ConnorJSONValue], offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            try store.transaction {
                let book = try self.book(bookID); let raw = try importDraftPreview(bookID: bookID,id: id)
                return try AccountLedgerCSVMapping.preview(book: book,raw: raw,sources: store.list(collection: "finance_sources",bookID: bookID),accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),conflicts: store.projectionConflicts(bookID: bookID),mapping: mapping,offset: offset,limit: limit)
            }
        }
    }
    @discardableResult public func stageCSVDraft(bookID: String, sourceName: String, content: String, delimiter: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            _ = try book(bookID); guard delimiter.utf8.count == 1, let separator = delimiter.utf8.first else { throw AccountLedgerError.invalid("请选择一种分隔符。") }
            let document = try AccountLedgerCSV.parse(content,delimiter: separator); let hash = SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x",$0) }.joined(); let suffix = key(requestID); let id = "import_draft_" + suffix
            if let old = try store.get(collection: "finance_batches",id: id) {
                guard text(old,"bookId") == bookID, text(old,"kind") == "csv_draft", Data(text(old,"sourceName").utf8) == Data(sourceName.utf8), text(old,"textSha256") == hash, text(old,"delimiter") == delimiter else { throw AccountLedgerError.invalid("请求内容已改变。") }; return old
            }
            var root = AccountLedgerContract.newRecord(id: id,bookID: bookID); root["kind"] = .string("csv_draft"); root["state"] = .string("draft"); root["sourceType"] = .string("delimited_text"); root["sourceName"] = .string(sourceName); root["textSha256"] = .string(hash); root["delimiter"] = .string(delimiter); root["rowCount"] = .number(Double(document.rows.count)); root["headers"] = .array(document.headers.map(ConnorJSONValue.string)); root["originalAvailability"] = .string("not_saved")
            let rows = try document.rows.enumerated().map { index, row -> [String: ConnorJSONValue] in
                var value = AccountLedgerContract.newRecord(id: "import_row_" + suffix + "_" + String(index + 1),bookID: bookID); value["kind"] = .string("csv_row"); value["batchId"] = .string(id); value["rowIndex"] = .number(Double(index + 1)); value["startLine"] = .number(Double(row.startLine)); value["cells"] = .array(row.cells.map(ConnorJSONValue.string)); if row.error != nil { value["parseError"] = .string("column_count") }; try AccountLedgerContract.validate(collection: "finance_sources",value: value); return value
            }
            try AccountLedgerContract.validate(collection: "finance_batches",value: root)
            try store.transaction { try store.save(collection: "finance_batches",value: root,requestID: requestID); for row in rows { try store.save(collection: "finance_sources",value: row,requestID: "import_row_request_" + suffix + "_" + String(AccountLedgerImportDraft.integer(row,"rowIndex")!)) } }; return root
        }
    }
    public func importDraftPreview(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            guard (0...100000).contains(offset), (1...200).contains(limit) else { throw AccountLedgerError.invalid("预览分页范围无效。") }
            return try store.transaction {
                _ = try book(bookID); guard let root = try store.get(collection: "finance_batches",id: id), text(root,"bookId") == bookID, AccountLedgerImportDraft.isDraft(collection: "finance_batches",value: root) else { throw AccountLedgerError.invalid("请选择当前账本的导入草稿。") }
                let rows = try store.list(collection: "finance_sources",bookID: bookID).filter { text($0,"kind") == "csv_row" && text($0,"batchId") == id }.sorted { (AccountLedgerImportDraft.integer($0,"rowIndex") ?? 0) < (AccountLedgerImportDraft.integer($1,"rowIndex") ?? 0) }
                let expected = AccountLedgerImportDraft.integer(root,"rowCount")!; let headers = try AccountLedgerImportDraft.strings(root,"headers").count; let ids = Set(rows.map { text($0,"id") })
                var structural = false
                for row in rows { let cells = try AccountLedgerImportDraft.strings(row,"cells").count; if AccountLedgerImportDraft.integer(row,"rowIndex")! > expected || (cells != headers) != (text(row,"parseError") == "column_count") { structural = true } }
                let conflicts = try store.conflicts(bookID: bookID).filter { text($0,"collection") == "finance_books" || text($0,"collection") == "finance_batches" && text($0,"id") == id || text($0,"collection") == "finance_sources" && ids.contains(text($0,"id")) }
                return ["draft": .object(root),"state": .string("draft"),"readyForMapping": .bool(rows.count == expected && !structural && conflicts.isEmpty),"receivedRowCount": .number(Double(rows.count)),"missingRowCount": .number(Double(max(0,expected - rows.count))),"errorRowCount": .number(Double(rows.filter { !text($0,"parseError").isEmpty }.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(rows.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"conflicts": .array(conflicts.map(ConnorJSONValue.object)),"postedTransactionCount": .number(0)]
            }
        }
    }

    @discardableResult public func adjustBalance(bookID: String, accountID: String, date: String, observedMinor: String, expectedBasis: String, note: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            let id = "adjustment_" + key(requestID)
            if let saved = try store.get(collection: "finance_transactions",id: id) {
                guard text(saved,"bookId") == bookID, text(saved,"accountId") == accountID, text(saved,"businessDate") == date, text(saved,"observedMinor") == observedMinor, text(saved,"basis") == expectedBasis, text(saved,"note") == note else { throw AccountLedgerError.invalid("请求内容已改变。") }
                guard let current = try store.get(collection: "finance_accounts",id: accountID), text(current,"adjustmentHeadId") == id else { throw AccountLedgerError.invalid("调整已保留，账户后来已变化，请查询当前依据。") }; return saved
            }
            return try store.transaction {
                let preview = try reconciliationPreview(bookID: bookID,accountID: accountID,date: date,observedMinor: observedMinor)
                guard text(preview,"basis") == expectedBasis, text(preview,"status") == "difference" else { throw AccountLedgerError.invalid("余额或核对依据已变化，请重新预览；未知期初和待核对状态不能直接调整。") }
                let delta = try AccountLedgerContract.minor(text(preview,"differenceMinor")); var account = try self.account(bookID: bookID,id: accountID)
                var node = transaction(id: id,bookID: bookID,kind: "adjustment",date: date,note: note,entries: [(accountID,NSDecimalNumber(decimal: delta).stringValue),(bookID + "_adjustment",NSDecimalNumber(decimal: -delta).stringValue)])
                node["revisionId"] = .string("rev_adjustment_" + key(requestID)); node["accountId"] = .string(accountID); node["observedMinor"] = .string(observedMinor); node["ledgerMinor"] = preview["ledgerMinor"]; node["basis"] = .string(expectedBasis)
                if !text(account,"adjustmentHeadId").isEmpty { node["previousAdjustmentId"] = account["adjustmentHeadId"]; node["previousAdjustmentRevisionId"] = account["adjustmentHeadRevisionId"] }
                try store.save(collection: "finance_transactions",value: node,requestID: requestID)
                account["parentRevisionId"] = account["revisionId"]; account["revisionId"] = .string("rev_adjustment_account_" + key(requestID)); account["adjustmentHeadId"] = .string(id); account["adjustmentHeadRevisionId"] = node["revisionId"]
                try store.save(collection: "finance_accounts",value: account,requestID: "adjust_account_" + key(requestID)); return node
            }
        }
    }
    public func canDiscardAdjustmentCandidate(bookID: String, id: String) throws -> Bool {
        try store.inContext {
            guard let value = try store.get(collection: "finance_transactions",id: id), text(value,"bookId") == bookID else { return false }
            return try AccountLedgerAdjustment.canDiscard(value,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),conflicts: store.projectionConflicts(bookID: bookID))
        }
    }
    @discardableResult public func discardAdjustmentCandidate(bookID: String, id: String, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            try store.transaction {
                guard var value = try store.get(collection: "finance_transactions",id: id), text(value,"bookId") == bookID else { throw AccountLedgerError.invalid("找不到当前账本的调整候选。") }
                let revision = "rev_discard_adjustment_" + key(requestID)
                if text(value,"revisionId") == revision, text(value,"parentRevisionId") == expectedRevision, value["voided"] == .bool(true) { return value }
                guard text(value,"revisionId") == expectedRevision, try canDiscardAdjustmentCandidate(bookID: bookID,id: id) else { throw AccountLedgerError.invalid("候选或采用链已变化，请先核对。") }
                value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string(revision); value["voided"] = .bool(true)
                try store.save(collection: "finance_transactions",value: value,requestID: requestID); return value
            }
        }
    }

    @discardableResult public func createCategory(bookID: String, name: String, categoryType: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            _ = try book(bookID); let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, ["expense","income"].contains(categoryType) else { throw AccountLedgerError.invalid("请填写分类名称，并选择支出或收入分类。") }
            let id = "category_" + key(requestID)
            if let old = try store.get(collection: "finance_accounts",id: id) {
                guard text(old,"bookId") == bookID, text(old,"name") == title, text(old,"accountType") == categoryType else { throw AccountLedgerError.invalid("请求内容已改变。") }; return old
            }
            var value = AccountLedgerContract.newRecord(id: id,bookID: bookID); value["name"] = .string(title); value["accountType"] = .string(categoryType); value["openingKnown"] = .bool(true)
            try store.save(collection: "finance_accounts",value: value,requestID: requestID); return value
        }
    }
    @discardableResult public func renameCategory(bookID: String, id: String, name: String, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try updateCategory(bookID: bookID,id: id,name: name,archived: nil,expectedRevision: expectedRevision,requestID: requestID) }
    }
    @discardableResult public func setCategoryArchived(bookID: String, id: String, archived: Bool, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext { try updateCategory(bookID: bookID,id: id,name: nil,archived: archived,expectedRevision: expectedRevision,requestID: requestID) }
    }
    private func updateCategory(bookID: String, id: String, name: String?, archived: Bool?, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        _ = try book(bookID); guard var value = try store.get(collection: "finance_accounts",id: id), text(value,"bookId") == bookID, ["expense","income"].contains(text(value,"accountType")) else { throw AccountLedgerError.invalid("请选择当前账本的支出或收入分类。") }
        let title = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text(value,"name"); guard !title.isEmpty else { throw AccountLedgerError.invalid("分类名称不能为空。") }
        let isArchived = archived ?? (value["archived"] == .bool(true)); let revision = "rev_category_" + key(requestID)
        if text(value,"revisionId") == revision { guard text(value,"parentRevisionId") == expectedRevision, text(value,"name") == title, (value["archived"] == .bool(true)) == isArchived else { throw AccountLedgerError.invalid("请求内容已改变。") }; return value }
        guard text(value,"revisionId") == expectedRevision else { throw AccountLedgerError.invalid("分类已变化，请重新核对。") }
        value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string(revision); value["name"] = .string(title); value["archived"] = .bool(isArchived); try store.save(collection: "finance_accounts",value: value,requestID: requestID); return value
    }
    public func canDiscardOpeningCandidate(bookID: String, id: String) throws -> Bool {
        return try store.inContext {
            guard let value = try store.get(collection: "finance_transactions",id: id), text(value,"bookId") == bookID else { return false }
            let accounts = try store.list(collection: "finance_accounts",bookID: bookID); let conflicts = try store.projectionConflicts(bookID: bookID)
            return AccountLedgerBusinessRules.canDiscardOpening(value,accounts: accounts) && !conflicts.contains { ["finance_books","finance_accounts"].contains(text($0,"collection")) || text($0,"id") == id }
        }
    }
    @discardableResult public func discardOpeningCandidate(bookID: String, id: String, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            return try store.transaction {
                guard var value = try store.get(collection: "finance_transactions",id: id), text(value,"bookId") == bookID else { throw AccountLedgerError.invalid("找不到当前账本的期初候选。") }
                let revision = "rev_discard_opening_" + key(requestID)
                if text(value,"revisionId") == revision, text(value,"parentRevisionId") == expectedRevision, value["voided"] == .bool(true) { return value }
                guard text(value,"revisionId") == expectedRevision, try canDiscardOpeningCandidate(bookID: bookID,id: id) else { throw AccountLedgerError.invalid("期初已采用、依赖未齐备或版本待核对，请重新核对账户。") }
                value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string(revision); value["voided"] = .bool(true)
                try store.save(collection: "finance_transactions",value: value,requestID: requestID); return value
            }
        }
    }
    public let store: AccountLedgerStore
    let reminderDeviceIDProvider: @Sendable () -> String
    public init(store: AccountLedgerStore,reminderDeviceID: @escaping @Sendable () -> String = { "" }) { self.store = store; reminderDeviceIDProvider = reminderDeviceID }
    private func text(_ value: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(value, key) }
    private func flag(_ value: [String: ConnorJSONValue], _ key: String) -> Bool { value[key] == .bool(true) }
    private func key(_ request: String) -> String { SHA256.hash(data: Data(request.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined() }
    private func book(_ id: String) throws -> [String: ConnorJSONValue] {
        guard let result = try store.get(collection: "finance_books", id: id) else { throw AccountLedgerError.invalid("找不到账本。") }; return result
    }
    public func account(bookID: String, id: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            guard let result = try store.get(collection: "finance_accounts", id: id), text(result, "bookId") == bookID, !flag(result, "archived") else { throw AccountLedgerError.invalid("账户不存在、不属于当前账本或已归档。") }; return result

        }
    }
    @discardableResult public func createBook(name: String, currency: String, timeZone: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            let id = "book_" + key(requestID)
            if let prior = try store.get(collection: "finance_books", id: id) {
                guard text(prior, "name") == name.trimmingCharacters(in: .whitespacesAndNewlines), text(prior, "currency") == currency, text(prior, "timeZone") == timeZone else { throw AccountLedgerError.invalid("请求内容已改变。") }; return prior
            }
            var value = AccountLedgerContract.newRecord(id: id, bookID: id)
            value["name"] = .string(name.trimmingCharacters(in: .whitespacesAndNewlines)); value["currency"] = .string(currency); value["timeZone"] = .string(timeZone)
            try store.transaction {
                try store.save(collection: "finance_books", value: value, requestID: requestID)
                for (code, name, type) in [("cash", "现金", "asset"), ("expense", "其他支出", "expense"), ("income", "其他收入", "income"), ("opening", "期初权益", "equity"), ("adjustment", "余额调整", "equity"), ("receivable", "报销应收", "asset")] {
                    var a = AccountLedgerContract.newRecord(id: id + "_" + code, bookID: id); a["name"] = .string(name); a["accountType"] = .string(type); a["openingKnown"] = .bool(code != "cash")
                    try store.save(collection: "finance_accounts", value: a, requestID: requestID + "_" + code)
                }
            }
            return value

        }
    }
    public func transaction(id: String, bookID: String, kind: String, date: String, note: String, entries: [(String, String)]) -> [String: ConnorJSONValue] {
        var value = AccountLedgerContract.newRecord(id: id, bookID: bookID); value["kind"] = .string(kind); value["businessDate"] = .string(date); value["note"] = .string(note)
        value["entries"] = .array(entries.map { .object(["accountId": .string($0.0), "amountMinor": .string($0.1)]) }); return value
    }
    @discardableResult public func completeOpening(bookID: String, accountID: String, openingMinor: String, date: String, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            _ = try book(bookID); guard AccountLedgerReconciliation.validDate(date) else { throw AccountLedgerError.invalid("账户开通日期无效。") }; let n = try AccountLedgerContract.minor(openingMinor)
            guard var value = try store.get(collection: "finance_accounts",id: accountID), text(value,"bookId") == bookID, ["asset","liability"].contains(text(value,"accountType")), accountID != bookID + "_receivable", !flag(value,"archived") else { throw AccountLedgerError.invalid("请选择当前账本未归档的资金账户。") }
            let revision = "rev_opening_account_" + key(requestID)
            if text(value,"revisionId") == revision { guard text(value,"parentRevisionId") == expectedRevision, text(value,"openingDate") == date, text(value,"openingMinor") == openingMinor else { throw AccountLedgerError.invalid("请求内容已改变。") }; return value }
            guard text(value,"revisionId") == expectedRevision else { throw AccountLedgerError.invalid("账户已变化，请重新核对。") }; guard !flag(value,"openingKnown") else { throw AccountLedgerError.invalid("期初已经确认，请通过余额调整处理。") }
            value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string(revision); value["openingKnown"] = .bool(true); value["openingDate"] = .string(date); value["openingMinor"] = .string(openingMinor)
            let openingID = "opening_" + key(requestID); if n != 0 { value["openingTransactionId"] = .string(openingID) }
            try store.transaction { try store.save(collection: "finance_accounts",value: value,requestID: requestID); if n != 0 { let signed = text(value,"accountType") == "liability" ? -n : n; try submit(transaction(id: openingID,bookID: bookID,kind: "opening",date: date,note: "补录账户期初",entries: [(accountID,NSDecimalNumber(decimal: signed).stringValue),(bookID + "_opening",NSDecimalNumber(decimal: -signed).stringValue)]),requestID: requestID + "_opening") } }; return value

        }
    }
    @discardableResult public func setAccountArchived(bookID: String, accountID: String, archived: Bool, expectedRevision: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            _ = try book(bookID)
            guard var value = try store.get(collection: "finance_accounts",id: accountID), text(value,"bookId") == bookID, ["asset","liability"].contains(text(value,"accountType")), accountID != bookID + "_receivable" else { throw AccountLedgerError.invalid("只能归档当前账本的资金账户。") }
            let revision = "rev_account_" + key(requestID)
            if text(value,"revisionId") == revision { guard text(value,"parentRevisionId") == expectedRevision, flag(value,"archived") == archived else { throw AccountLedgerError.invalid("请求内容已改变。") }; return value }
            guard text(value,"revisionId") == expectedRevision else { throw AccountLedgerError.invalid("记录已变化，请重新核对。") }
            value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string(revision); value["archived"] = .bool(archived); try store.save(collection: "finance_accounts",value: value,requestID: requestID); return value

        }
    }
    @discardableResult public func createAccount(bookID: String, name: String, type: String, openingMinor: String?, date: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            _ = try book(bookID); guard ["asset", "liability"].contains(type) else { throw AccountLedgerError.invalid("资金账户类型无效。") }
            let id = "account_" + key(requestID)
            if let prior = try store.get(collection: "finance_accounts", id: id) {
                guard text(prior, "bookId") == bookID, text(prior, "name") == name, text(prior, "accountType") == type, text(prior, "openingDate") == date, text(prior, "openingMinor") == (openingMinor ?? "") else { throw AccountLedgerError.invalid("请求内容已改变。") }; return prior
            }
            var value = AccountLedgerContract.newRecord(id: id, bookID: bookID); value["name"] = .string(name); value["accountType"] = .string(type); value["openingKnown"] = .bool(openingMinor != nil); value["openingDate"] = .string(date); value["openingMinor"] = openingMinor.map(ConnorJSONValue.string) ?? .null
            if let openingMinor, try AccountLedgerContract.minor(openingMinor) != 0 { value["openingTransactionId"] = .string("opening_" + key(requestID)) }
            try store.transaction {
                try store.save(collection: "finance_accounts", value: value, requestID: requestID)
                if let openingMinor {
                    var n = try AccountLedgerContract.minor(openingMinor); if type == "liability" { n = -n }
                    if n != 0 { try submit(transaction(id: "opening_" + key(requestID), bookID: bookID, kind: "opening", date: date, note: "账户期初", entries: [(id, NSDecimalNumber(decimal: n).stringValue), (bookID + "_opening", NSDecimalNumber(decimal: -n).stringValue)]), requestID: requestID + "_opening") }
                }
            }
            return value

        }
    }
    private func entries(_ value: [String: ConnorJSONValue]) throws -> [[String: ConnorJSONValue]] {
        guard case let .array(items)? = value["entries"] else { throw AccountLedgerError.invalid("缺少交易分录。") }
        return try items.map { guard case let .object(entry) = $0 else { throw AccountLedgerError.invalid("分录内容无效。") }; return entry }
    }
    private func positive(_ value: [String: ConnorJSONValue]) throws -> Decimal {
        try entries(value).reduce(Decimal.zero) { sum, entry in let n = try AccountLedgerContract.minor(text(entry, "amountMinor")); return sum + max(n, 0) }
    }
    @discardableResult public func record(bookID: String, kind: String, amount: String, from: String, to: String, date: String, note: String, requestID: String, originalID: String? = nil, sharedCost: Bool = false) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            let currency = text(try book(bookID), "currency"); let n = try AccountLedgerContract.parseAmount(amount, currency: currency); let id = "tx_" + key(requestID)
            var value = transaction(id: id, bookID: bookID, kind: kind, date: date, note: note, entries: [(to, n), (from, "-" + n)]); value["originalTransactionId"] = originalID.map(ConnorJSONValue.string)
            if sharedCost {
                guard kind == "refund",originalID != nil else { throw AccountLedgerError.invalid("分摊收回须关联原消费。") }
                value["recoveryKind"] = .string("shared_cost")
            }
            if let prior = try store.get(collection: "finance_transactions", id: id) {
                guard ["bookId", "kind", "businessDate", "note", "entries", "originalTransactionId", "recoveryKind"].allSatisfy({ prior[$0] == value[$0] }) else { throw AccountLedgerError.invalid("请求内容已改变。") }; return prior
            }
            let ft = text(try account(bookID: bookID, id: from), "accountType"); let tt = text(try account(bookID: bookID, id: to), "accountType"); let funds = ["asset", "liability"]
            let valid: Bool
            switch kind {
            case "expense": valid = funds.contains(ft) && tt == "expense"
            case "income": valid = ft == "income" && funds.contains(tt)
            case "transfer": valid = funds.contains(ft) && funds.contains(tt)
            case "repayment": valid = ft == "asset" && tt == "liability"
            case "refund": valid = ft == "expense" && funds.contains(tt)
            case "claim": valid = funds.contains(ft) && tt == "asset"
            default: valid = false
            }
            guard from != to, valid else { throw AccountLedgerError.invalid("交易类型与账户不匹配。") }
            if kind == "refund" {
                guard let original = try store.get(collection: "finance_transactions",id: originalID ?? "") else { throw AccountLedgerError.invalid("退款须关联原消费。") }
                value["originalRevisionId"] = original["revisionId"]; value["originalBasis"] = .string(try AccountLedgerBusinessRules.basis(original))
            }
            try submit(value, requestID: requestID); return value

        }
    }
    public func submit(_ value: [String: ConnorJSONValue], requestID: String) throws {
        return try store.inContext {
            try store.transaction {
                try AccountLedgerContract.validate(collection: "finance_transactions", value: value); let bookID = text(value, "bookId"); _ = try book(bookID)
                for entry in try entries(value) { let a = try account(bookID: bookID, id: text(entry, "accountId")); let opened = text(a, "openingDate"); guard opened.isEmpty || text(value, "businessDate") >= opened else { throw AccountLedgerError.invalid("流水早于账户开通日期。") } }
                if text(value, "kind") == "refund" {
                    guard let original = try store.get(collection: "finance_transactions", id: text(value, "originalTransactionId")), text(original, "bookId") == bookID, text(original, "kind") == "expense", !flag(original, "voided") else { throw AccountLedgerError.invalid("退款须关联有效原消费。") }
                    let refunds = try store.list(collection: "finance_transactions", bookID: bookID).filter { text($0, "kind") == "refund" && text($0, "originalTransactionId") == text(original, "id") && text($0, "id") != text(value, "id") && !flag($0, "voided") }
                    var refunded = Decimal.zero; for refund in refunds { refunded += try positive(refund) }
                    guard try refunded + positive(value) <= positive(original) else { throw AccountLedgerError.invalid("退款超过剩余可退金额。") }
                    var categories = Set<String>(); for entry in try entries(original) { if try AccountLedgerContract.minor(text(entry, "amountMinor")) > 0 { categories.insert(text(entry, "accountId")) } }
                    for entry in try entries(value) { if try AccountLedgerContract.minor(text(entry, "amountMinor")) < 0, !categories.contains(text(entry, "accountId")) { throw AccountLedgerError.invalid("退款分类须关联原消费分类。") } }
                }
                try store.save(collection: "finance_transactions", value: value, requestID: requestID)
            }

        }
    }
    public func void(id: String, expectedRevision: String, requestID: String) throws {
        return try store.inContext {
            guard var value = try store.get(collection: "finance_transactions", id: id), !["opening","adjustment"].contains(text(value, "kind")) else { throw AccountLedgerError.invalid("期初和调整依据须保留，未采用候选请使用专用处置。") }
            guard try !store.list(collection: "finance_transactions", bookID: text(value, "bookId")).contains(where: { text($0, "originalTransactionId") == id && !flag($0, "voided") }) else { throw AccountLedgerError.invalid("请先处理关联退款。") }
            value["parentRevisionId"] = .string(expectedRevision); value["revisionId"] = .string("rev_" + key(requestID)); value["voided"] = .bool(true)
            try store.save(collection: "finance_transactions", value: value, requestID: requestID)

        }
    }
    public func summary(bookID: String, from: String, toExclusive: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext { try store.transaction {
            let b = try book(bookID); guard from < toExclusive else { throw AccountLedgerError.invalid("期间起始必须早于结束。") }
            let accounts = Dictionary(uniqueKeysWithValues: try store.list(collection: "finance_accounts", bookID: bookID).map { (text($0, "id"), $0) }); var balances: [String: Decimal] = [:]; var income = Decimal.zero; var expense = Decimal.zero
            let transactions = try store.list(collection: "finance_transactions",bookID: bookID)
            let facts = try store.projectionConflicts(bookID: bookID); let inactive = AccountLedgerCSVWithdrawalAdmission.inactive(facts)
            let pending = try AccountLedgerProjection.pending(book: bookID,accounts: Array(accounts.values),transactions: transactions,conflicts: facts)
            let pendingAccounts = try AccountLedgerProjection.pendingAccounts(book: bookID,accounts: Array(accounts.values),transactions: transactions,conflicts: facts)
            let excluded = transactions.filter { pending.contains(text($0,"id")) && !inactive.contains(text($0,"id")) && text($0,"businessDate") < toExclusive }.map { text($0,"id") }
            for value in transactions.filter({ !flag($0, "voided") && !pending.contains(text($0,"id")) && text($0, "businessDate") < toExclusive }) {
                for entry in try entries(value) {
                    let id = text(entry, "accountId"); guard let a = accounts[id] else { throw AccountLedgerError.invalid("账户尚未同步。") }; let n = try AccountLedgerContract.minor(text(entry, "amountMinor")); balances[id, default: 0] += n
                    if text(value, "businessDate") >= from { if text(a, "accountType") == "expense" { expense += n }; if text(a, "accountType") == "income" { income -= n } }
                }
            }
            let unknown = accounts.values.filter { ["asset", "liability"].contains(text($0, "accountType")) && !flag($0, "openingKnown") }
            var movements: [String: Decimal] = [:]
            for a in unknown { let id = text(a,"id"); movements[id] = balances.removeValue(forKey: id) ?? 0 }
            for id in pendingAccounts { balances.removeValue(forKey: id); movements.removeValue(forKey: id) }
            let net = balances.reduce(Decimal.zero) { sum, item in ["asset", "liability"].contains(text(accounts[item.key]!, "accountType")) ? sum + item.value : sum }
            func money(_ n: Decimal) -> ConnorJSONValue { .string(NSDecimalNumber(decimal: n).stringValue) }
            return ["bookId": .string(bookID), "currency": .string(text(b, "currency")), "from": .string(from), "toExclusive": .string(toExclusive), "incomeMinor": money(income), "expenseMinor": money(expense), "surplusMinor": money(income - expense), "netAssetsMinor": money(net), "unknownOpeningAccounts": .number(Double(unknown.count)), "unknownOpeningMovements": .object(movements.mapValues(money)), "pendingAccountCount": .number(Double(pendingAccounts.count)), "pendingAccountIds": .array(pendingAccounts.sorted().map(ConnorJSONValue.string)), "pendingTransactionCount": .number(Double(excluded.count)), "pendingTransactionIds": .array(excluded.prefix(200).map(ConnorJSONValue.string)), "coverage": .string("仅含已录入且无争议的有效记录"), "balances": .object(balances.mapValues(money))]

        } }
    }
}
