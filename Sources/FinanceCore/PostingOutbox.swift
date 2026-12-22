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
              let row = change.replacement, row.id == change.txID, row.original_tx_id == nil, row.note == nil, row.refundHold == nil,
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

    func checkIdentities(_ inbox: FinanceInbox, scope: FinanceSession.Scope, keys:[String:SymmetricKey],
                         command: Mutation, operation: String) throws {
        guard inbox.owner==scope.owner, inbox.epoch==scope.epoch, inbox.highWater==inbox.received,
              inbox.items.count==inbox.received else { throw FinanceError.stale }
        let digest=try PostingDigests(json:Self.packet(command,operation:operation))
        for (cursor,item) in inbox.items {
            try Task.checkCancellation()
            if item.record.recordId==record.recordId {
                guard item.deviceId==scope.device,item.record==record else { throw FinanceError.corrupt }
            }
            guard let key=keys[item.record.envelope.keyVersion] else { throw FinanceError.denied }
            var bytes=try item.record.open(owner:scope.owner,epoch:scope.epoch,key:key)
            defer { bytes.resetBytes(in:bytes.indices) }
            if bytes.first==91 { continue } // Detached manifest, no operation ID.
            _=try PostingDigests.entityCanonical(bytes)
            guard let row=try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
                  let book=row["book_id"] as? String else { throw FinanceError.invalid }
            guard book==command.bookID else { continue }
            let sameOperation=(row["op_id"] as? String)==operation
            let sameCommand=(row["command_id"] as? String)==command.requestID
            if !sameOperation && !sameCommand { continue }
            guard inbox.states[cursor] != .conflict,inbox.states[cursor] != .quarantined,
                  row["kind"] as? String=="posting.create" else { throw FinanceError.corrupt }
            let remote=try PostingDigests(json:bytes)
            guard (!sameOperation || remote.operation==digest.operation),
                  (!sameCommand || remote.command==digest.command) else { throw FinanceError.corrupt }
        }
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
