import Foundation
import CryptoKit

/// Exact source identity creates no financial posting. Literal UTF-8 is never normalised.
enum AccountLedgerExternalIdentity {
    typealias Record = [String: ConnorJSONValue]
    private static let fields = ["platform","sourceAccount","externalTransactionId","eventType"]
    private static let limits = [128,1024,512,128]
    private static func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    private static func id(_ s: String) -> Bool { s.range(of: #"\A[a-zA-Z0-9_-]{1,128}\z"#,options: .regularExpression) != nil }
    private static func hex(_ s: String) -> Bool { s.range(of: #"\A[0-9a-f]{64}\z"#,options: .regularExpression) != nil }
    private static func sha(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x",$0) }.joined() }
    private static func hash(_ values: [String]) -> String { sha(values.map { String($0.utf8.count) + ":" + $0 }.joined()) }
    static func isIdentity(collection: String, value: Record?) -> Bool {
        guard collection == "finance_sources", let value else { return false }
        return text(value,"kind") == "external_identity" || text(value,"id").hasPrefix("external_source_") || value["sourceIdentityVersion"] != nil
    }
    static func key(book: String, identity: Record) throws -> String {
        guard id(book), Set(identity.keys) == Set(fields) else { throw AccountLedgerError.invalid("外部来源身份须完整提供四个文本字段。") }
        var values: [String] = []
        for (i,f) in fields.enumerated() {
            guard case let .string(s)? = identity[f], !s.isEmpty, s.utf8.contains(where: { $0 != 32 }), !s.utf8.contains(where: { $0 < 32 || $0 == 127 }), s.utf8.count <= limits[i] else { throw AccountLedgerError.invalid("外部来源身份为空、含控制字符或超过长度限制。") }; values.append(s)
        }
        return hash(["external-source-identity-v1",book] + values)
    }
    private static func identity(_ v: Record) -> Record { var r: Record = [:]; for f in fields { r[f] = v[f] ?? .null }; return r }
    private static func requestDigest(_ v: Record) -> String { hash(["external-source-binding-v1",text(v,"bookId"),text(v,"identityKey"),text(v,"transactionId"),text(v,"transactionRevisionId"),text(v,"reason"),text(v,"creationKey")]) }
    static func build(book: String, identity: Record, transaction: String, revision: String, reason: String, request: String) throws -> Record {
        guard !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, request.utf16.count <= 128, !request.contains("\0") else { throw AccountLedgerError.invalid("缺少稳定请求标识。") }
        let k = try key(book: book,identity: identity); let creation = sha(request); let initial = "rev_external_" + creation.prefix(24)
        var v: Record = ["schemaVersion": .number(2),"id": .string("external_source_" + k.prefix(24)),"bookId": .string(book),"kind": .string("external_identity"),"sourceIdentityVersion": .number(1),"identityKey": .string(k),"creationKey": .string(creation),"identityRevisionId": .string(initial),"revisionId": .string(initial),"transactionId": .string(transaction),"transactionRevisionId": .string(revision),"reason": .string(reason)]
        for f in fields { v[f] = identity[f] }; v["requestDigest"] = .string(requestDigest(v)); try validate(collection: "finance_sources",value: v); return v
    }
    static func validate(collection: String, value v: Record) throws {
        guard isIdentity(collection: collection,value: v) else { return }
        let k = try key(book: text(v,"bookId"),identity: identity(v)); let creation = text(v,"creationKey"); let reason = text(v,"reason")
        guard text(v,"kind") == "external_identity", case let .number(n)? = v["sourceIdentityVersion"], n == 1,
              text(v,"identityKey") == k, text(v,"id") == "external_source_" + k.prefix(24), hex(creation), text(v,"identityRevisionId") == "rev_external_" + creation.prefix(24), id(text(v,"transactionId")), id(text(v,"transactionRevisionId")), !reason.isEmpty, reason.utf8.contains(where: { $0 != 32 && !((9...13).contains($0)) }), !reason.contains("\0"), reason.utf8.count <= 4096, text(v,"requestDigest") == requestDigest(v) else { throw AccountLedgerError.invalid("外部来源绑定的身份、目标或请求依据无效。") }
    }
    static func checkWrite(collection: String, value: Record, old: Record?) throws {
        guard !isIdentity(collection: collection,value: value), !isIdentity(collection: collection,value: old) else { throw AccountLedgerError.invalid("外部来源身份须通过专用绑定操作保存，保留原有绑定与审计。") }
    }
    static func lookup(book: String, identity: Record, binding: Record?, occupied: Bool, transaction: Record?, bookConflict: Bool, identityConflict: Bool, transactionPending: Bool, compensated: Bool) throws -> Record {
        if let binding { try AccountLedgerContract.validate(collection: "finance_sources",value: binding) }
        let k = try key(book: book,identity: identity); let matches = binding.map { text($0,"identityKey") == k && text($0,"bookId") == book } ?? false; var status = "unbound"; var reason = ""
        if bookConflict { status = "pending"; reason = "book_conflict" }
        else if identityConflict { status = "pending"; reason = "identity_conflict" }
        else if binding != nil && !matches { status = "collision"; reason = "identity_collision" }
        else if binding == nil && occupied { status = "reserved"; reason = "identity_reserved" }
        else if let binding {
            if let transaction, text(transaction,"bookId") == book, text(transaction,"id") == text(binding,"transactionId") {
                if transaction["voided"] == .bool(true) { status = "voided"; reason = "transaction_voided" }
                else if transactionPending { status = "pending"; reason = "transaction_pending" }
                else if compensated { status = "compensated"; reason = "transaction_compensated" }
                else if text(transaction,"revisionId") != text(binding,"transactionRevisionId") { status = "changed"; reason = "transaction_changed" }
                else { status = "bound" }
            } else { status = "pending"; reason = "transaction_missing" }
        }
        return ["state": .string("external_identity_lookup"),"bookId": .string(book),"identity": .object(identity),"identityKey": .string(k),"bindingId": .string("external_source_" + k.prefix(24)),"status": .string(status),"blockingReason": .string(reason),"identityMatches": .bool(matches),"availableForBinding": .bool(status == "unbound"),"currentTransactionValid": .bool(status == "bound"),"binding": binding.map(ConnorJSONValue.object) ?? .null,"transaction": transaction.map(ConnorJSONValue.object) ?? .null,"postedTransactionCount": .number(0)]
    }
}
