import Foundation

extension AccountLedgerService {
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
