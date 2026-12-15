#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

/// One immutable delivery, never a journal mutation. The fixture caller keeps
/// the original envelope until its receipt is confirmed or a conflict resolved.
struct SyntheticFinanceUpload {
    enum Result: Equatable, Sendable {
        case received(cursor: Int64)
        case missing, conflict, needsRotation
        case rejected(String)
    }

    private let id: String
    private let digest: Data
    let push, lookup, repair: Data

    init(record: FinanceRecord, scope: FinanceSession.Scope, key: SymmetricKey) throws {
        guard let owner = Int64(scope.owner), owner > 0 else { throw FinanceError.denied }
        // Authenticate the original scope and require canonical Base64, UUID,
        // algorithm and decimal version before interpolating these ASCII fields.
        var body = try record.open(owner: scope.owner, epoch: scope.epoch, key: key)
        defer { body.resetBytes(in: body.indices) }
        id = record.recordId
        let e = record.envelope
        // Go json.Marshal uses declaration order here, not alphabetical order.
        let compact = Data(#"{"alg":"\#(e.alg)","keyVersion":"\#(e.keyVersion)","nonce":"\#(e.nonce)","ciphertext":"\#(e.ciphertext)"}"#.utf8)
        guard compact.count <= 1 << 20 else { throw FinanceError.overflow }
        digest = Data(SHA256.hash(data: compact))
        repair = Data(#"{"epoch":"\#(scope.epoch)","recordId":"\#(record.recordId)","envelope":"#.utf8)
            + compact + Data("}".utf8)
        struct Push: Encodable { let epoch, deviceId: String; let records: [FinanceRecord] }
        struct Lookup: Encodable { let epoch: String; let recordIds: [String] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        push = try encoder.encode(Push(epoch: scope.epoch, deviceId: scope.device, records: [record]))
        lookup = try encoder.encode(Lookup(epoch: scope.epoch, recordIds: [id]))
    }

    private func rows(_ data: Data, field: String) throws -> [[String: String]] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: [[String: String]]],
              object.count == 1, let rows = object[field], rows.count <= 1,
              rows.allSatisfy({ $0["recordId"] == id }) else { throw FinanceError.corrupt }
        return rows
    }

    private func cursor(_ row: [String: String]) throws -> Int64 {
        guard let raw = row["cursor"], let n = Int64(raw), n > 0, String(n) == raw else { throw FinanceError.corrupt }
        return n
    }

    func receipt(_ bytes: Data) throws -> Result {
        guard let row = try rows(bytes, field: "records").first else { return .missing }
        let position = try cursor(row)
        guard row.count == 3, let raw = row["digest"], let actual = Data(base64Encoded: raw),
              actual.count == 32, actual.base64EncodedString() == raw else { throw FinanceError.corrupt }
        return actual == digest ? .received(cursor: position) : .conflict
    }

    func result(_ bytes: Data) throws -> Result {
        guard let row = try rows(bytes, field: "results").first, row.count == 3 else { throw FinanceError.corrupt }
        switch row["status"] {
        case "accepted", "duplicate": return try .received(cursor: cursor(row))
        case "rejected":
            guard let code = row["code"] else { throw FinanceError.corrupt }
            switch code {
            case "ID_CONFLICT": return .conflict
            case "KEY_EXPIRED": return .needsRotation
            case "INVALID_ENVELOPE", "QUOTA_EXCEEDED", "NONCE_REUSED": return .rejected(code)
            default: throw FinanceError.unsupported
            }
        default: throw FinanceError.corrupt
        }
    }
}
#endif
