#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

struct PostingOutbox: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable { case sealed, attempted, receipt, verified, conflict }
    let record: FinanceRecord
    var stage: Stage = .sealed
    var cursor: Int64?

    // Never serialize a local journal or silently reduce a multi-entity command.
    static func packet(_ command: Mutation, operation: String) throws -> Data {
        guard command.changes.count == 1, let change = command.changes.first, change.parent == nil,
              let row = change.replacement, row.id == change.txID, row.original_tx_id == nil, row.note == nil,
              command == Mutation(requestID: command.requestID, bookID: command.bookID,
                                  currency: command.currency, changes: [change]) else { throw FinanceError.denied }
        var body: [String: Any] = ["currency": command.currency.rawValue, "business_date": row.business_date,
                                   "entries": row.entries.map { [$0.account, String($0.amount)] }]
        if let source = row.strong_key {
            guard source.utf8.count == 64, source.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw FinanceError.invalid }
            body["strong_key"] = source
        }
        let payload: [String: Any] = ["schema_version": "1", "rules_version": "1", "kind": "posting.create",
            "book_id": command.bookID, "op_id": operation, "command_id": command.requestID, "entity_id": row.id,
            "affected_ids": [row.id], "dependencies": [String](), "parents": [String](), "body": body]
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        _ = try PostingDigests(json: bytes)
        return bytes
    }

    struct Store: Sendable {
        let file: URL
        private let aad: Data
        private let key: SymmetricKey

        init(local: URL, master: SymmetricKey, scope: FinanceSession.Scope, book: String, operation: String) throws {
            aad = try JSONEncoder().encode(["finance_posting_outbox_v1", scope.owner, scope.epoch, scope.device, book, operation])
            let salt = Data(SHA256.hash(data: aad))
            file = local.appendingPathExtension("send-" + salt.map { String(format: "%02x", $0) }.joined())
            key = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt, info: aad, outputByteCount: 32)
        }

        func read() throws -> PostingOutbox {
            let attrs = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, let size = attrs.fileSize,
                  size <= 2 << 20 else { throw FinanceError.corrupt }
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let raw = try AES.GCM.open(box, using: key, authenticating: aad)
            let slot = try JSONDecoder().decode(PostingOutbox.self, from: raw)
            guard (slot.cursor != nil) == (slot.stage == .receipt || slot.stage == .verified),
                  (slot.cursor ?? 1) > 0 else { throw FinanceError.corrupt }
            return slot
        }

        func write(_ slot: PostingOutbox) throws {
            let data = try JSONEncoder().encode(slot)
            guard let bytes = try AES.GCM.seal(data, using: key, authenticating: aad).combined else { throw FinanceError.corrupt }
            try bytes.write(to: file, options: .atomic)
        }
    }
}
#endif
