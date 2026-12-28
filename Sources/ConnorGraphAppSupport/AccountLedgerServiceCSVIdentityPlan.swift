import Foundation

extension AccountLedgerService {
    public func csvIdentityPlanView(bookID: String, id: String, offset: Int = 0, limit: Int = 100) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            guard try store.get(collection: "finance_books",id: bookID) != nil, let root = try store.get(collection: "finance_batches",id: id), AccountLedgerContract.text(root,"bookId") == bookID, AccountLedgerContract.text(root,"kind") == "csv_identity_plan", case let .object(mapping)? = root["identityMapping"] else { throw AccountLedgerError.invalid("身份核对计划尚未到达当前账本。") }; var current: [String: ConnorJSONValue]?
            do { current = try csvIdentityMappingPreviewCore(bookID: bookID,reviewID: AccountLedgerContract.text(root,"reviewId"),mapping: mapping,offset: 0,limit: 1,allRows: false) } catch is AccountLedgerError { current = nil }
            return try AccountLedgerCSVIdentityPlanView.preview(root: root,sources: store.list(collection: "finance_sources",bookID: bookID),actual: store.conflicts(bookID: bookID),current: current,offset: offset,limit: limit)
        } }
    }
    public func saveCSVIdentityPlan(bookID: String, reviewID: String, mapping: [String: ConnorJSONValue], expectedBasis: String, requestID: String) throws -> [String: ConnorJSONValue] {
        try store.inContext {
            let config = try AccountLedgerCSVIdentityMapping.mapping(book: bookID,value: mapping,columns: nil); let digest = try AccountLedgerCSVIdentityPlan.requestDigest(book: bookID,review: reviewID,basis: expectedBasis,mapping: config,request: requestID)
            return try store.transaction {
                if let receipt = try store.csvIdentityPlanReceipt(digest: digest,requestID: requestID) { return receipt }
                let preview = try csvIdentityMappingPreviewCore(bookID: bookID,reviewID: reviewID,mapping: config,offset: 0,limit: 100,allRows: true)
                guard preview["readyForIdentityPlan"] == .bool(true), AccountLedgerContract.text(preview,"basis") == expectedBasis, let review = try store.get(collection: "finance_batches",id: reviewID) else { throw AccountLedgerError.invalid("核对、来源身份或账务依据已变化，请重新预览后保存身份快照。") }
                let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; let plan = try AccountLedgerCSVIdentityPlan.build(review: review,preview: preview,request: requestID,recordedAt: formatter.string(from: Date())); try store.insertCSVIdentityPlan(plan,requestID: requestID); return plan.root
            }
        }
    }
}
