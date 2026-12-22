#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

// A separate fixture-only capability. A local wallet import or a previous
// session alone never grants permission to send a batch.
final class ImportSendAccess: @unchecked Sendable {
    private let mutex = NSLock()
    private let session: FinanceSession
    private let book: String
    private let signingKey: Data
    private var enabled: Bool
    let version: Int64
    let keys: [String: SymmetricKey]

    init(session: FinanceSession, book: String, signingKey: Data, enabled: Bool,
         version: Int64, keys: [String: SymmetricKey]) {
        self.session = session
        self.book = book
        self.signingKey = signingKey
        self.enabled = enabled
        self.version = version
        self.keys = keys
    }

    func noticeSigner(_ current:FinanceSession,book:String) throws -> Data {
        try check(current,book:book)
        return signingKey
    }

    func revoke() { mutex.withLock { enabled = false } }

    func check(_ current: FinanceSession, book: String, transport: SyntheticFinancePull? = nil) throws {
        guard current === session, self.book == book, signingKey.count == 32,
              version > 0, keys[String(version)]?.bitCount == 256 else { throw FinanceError.denied }
        if let transport {
            guard transport.scope == current.scope, transport.signer.publicKey.rawRepresentation == signingKey
            else { throw FinanceError.denied }
        }
        try whileEnabled {}
    }

    func whileEnabled<T>(_ action: () throws -> T) throws -> T {
        try mutex.withLock {
            guard enabled else { throw FinanceError.denied }
            return try action()
        }
    }
}

struct ImportBatchOutbox: Codable, Equatable, Sendable {
    struct Binding: Codable, Sendable, Equatable {
        let owner, epoch, device, book, batch: String
        let minimumVersion: Int64
    }

    let binding: Binding
    let operation, command: String
    let partCount: Int
    private(set) var records: [FinanceRecord]
    private(set) var cursors = [Int64]()
    private(set) var uncertain = false
    private(set) var cancellation: Bool? = nil
    var cancelling: Bool { cancellation == true }
    var complete: Bool { cancelling ? cursors.count == records.count : cursors.count == partCount + 1 }
    var canCancel: Bool { !uncertain && !cancelling && records.count == partCount && cursors.count <= partCount }

    func validateFeed(_ inbox:FinanceInbox,keys:[String:SymmetricKey]) throws {
        guard inbox.owner==binding.owner,inbox.epoch==binding.epoch,inbox.received==inbox.highWater,
              inbox.items.count==inbox.received,Set(records.map(\.recordId)).count==records.count,
              cursors.count<=records.count else { throw FinanceError.stale }
        let slots=Dictionary(uniqueKeysWithValues:records.enumerated().map { ($1.recordId,$0) })
        for (i,cursor) in cursors.enumerated() {
            try inbox.validateReceipt(cursor, record:records[i], device:binding.device)
        }
        for (cursor,item) in inbox.items {
            try Task.checkCancellation()
            if let slot=slots[item.record.recordId] {
                guard item.deviceId==binding.device,item.record==records[slot],
                      slot>=cursors.count || cursors[slot]==cursor,
                      inbox.states[cursor] != .quarantined,inbox.states[cursor] != .conflict else { throw FinanceError.corrupt }
                continue
            }
            guard let key=keys[item.record.envelope.keyVersion] else { throw FinanceError.denied }
            var bytes=try item.record.open(owner:binding.owner,epoch:binding.epoch,key:key)
            defer { bytes.resetBytes(in:bytes.indices) }
            if bytes.first==91 { continue }
            _=try PostingDigests.entityCanonical(bytes)
            guard let row=try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
                  let book=row["book_id"] as? String else { throw FinanceError.invalid }
            guard book==binding.book else { continue }
            guard row["op_id"] as? String != operation,row["command_id"] as? String != command,
                  row["batch_id"] as? String != binding.batch else { throw FinanceError.corrupt }
        }
    }

    private static func cancellationBody(_ binding: Binding, operation: String, command: String) throws -> Data {
        let fields = ["kind":"import.cancel", "schema_version":"1", "rules_version":"1", "currency":"CNY",
                      "book_id":binding.book, "batch_id":binding.batch, "op_id":operation, "command_id":command]
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        _ = try ImportBatchEvent(data)
        return data
    }

    mutating func cancelUnsent(access: ImportSendAccess) throws {
        guard canCancel, let key = access.keys[String(access.version)] else { throw FinanceError.stale }
        let body = try Self.cancellationBody(binding, operation: operation, command: command)
        let cancel = try FinanceRecord.seal(body, owner: binding.owner, epoch: binding.epoch,
                                            version: String(access.version), key: key)
        records = Array(records.prefix(cursors.count)) + [cancel]
        cancellation = true
    }

    static func payloads(_ command: Mutation, operation: String, scope: FinanceSession.Scope,
                         journal: Journal, finalIDs: [String]? = nil) throws -> [Data] {
        guard let receipt = command.walletImport, let b = receipt.sendBinding,
              b.owner == scope.owner, b.epoch == scope.epoch, b.device == scope.device, b.book == journal.bookID,
              command.bookID == b.book, command.currency == .CNY, journal.ledger.currency == .CNY,
              command.bankEvidence == nil, command.withdrawal == nil, receipt.importBatch == nil,
              receipt.supportsWithdrawal, (1...10_000).contains(command.changes.count),
              receipt.added.count == command.changes.count else { throw FinanceError.denied }
        let common: [String: String] = ["schema_version": "1", "rules_version": "1", "currency": "CNY",
            "book_id": b.book, "batch_id": b.batch, "op_id": operation, "command_id": command.requestID]
        var result = [Data](), descriptors = [[String]](), sum: Int64 = 0
        func append(_ fields: [String: Any]) throws {
            let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
            _ = try ImportBatchEvent(body)
            result.append(body)
        }
        for start in stride(from: 0, to: command.changes.count, by: 500) {
            try Task.checkCancellation()
            var subtotal: Int64 = 0
            let rows = try command.changes[start..<min(start + 500, command.changes.count)].map { change -> [String] in
                guard change.parent == nil, let tx = change.replacement, tx.id == change.txID,
                      tx.original_tx_id == nil, let source = tx.strong_key, tx.entries.count == 2,
                      journal.ledger.accounts[tx.entries[0].account] == .expense,
                      journal.ledger.accounts[tx.entries[1].account] == .asset,
                      tx.entries[0].amount > 0, tx.entries[1].amount == -tx.entries[0].amount
                else { throw FinanceError.unsupported }
                try ImportBatchEvent.add(tx.entries[0].amount, to: &subtotal)
                return [tx.id, tx.business_date, source, tx.entries[0].account, tx.entries[1].account, String(tx.entries[0].amount)]
            }
            try ImportBatchEvent.add(subtotal, to: &sum)
            let hash = SHA256.hash(data: try JSONEncoder().encode(rows)).map { String(format: "%02x", $0) }.joined()
            let index = String(descriptors.count)
            descriptors.append([index, hash, String(rows.count), String(subtotal)])
            var fields: [String: Any] = common
            fields["kind"] = "import.part"
            fields["index"] = index
            fields["rows"] = rows
            fields["digest"] = hash
            try append(fields)
        }
        guard let finalIDs else { return result }
        var manifest: [String: Any] = common
        manifest["record_ids"] = finalIDs
        manifest["kind"] = "import.commit"
        manifest["parts"] = descriptors
        manifest["count"] = String(command.changes.count)
        manifest["total"] = String(sum)
        try append(manifest)
        return result
    }

    struct Store {
        let file: URL
        private let aad: Data
        private let key: SymmetricKey

        init(local: URL, master: SymmetricKey, binding: Binding, operation: String) throws {
            let b = binding
            aad = try JSONEncoder().encode(["finance_batch_outbox_v1", b.owner, b.epoch, b.device, b.book, b.batch, operation])
            let salt = Data(SHA256.hash(data: aad))
            file = local.appendingPathExtension("send-" + salt.map { String(format: "%02x", $0) }.joined())
            key = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt, info: aad, outputByteCount: 32)
        }

        func read() throws -> ImportBatchOutbox? {
            let bytes: Data
            do { bytes = try Data(contentsOf: file) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: aad)
            return try JSONDecoder().decode(ImportBatchOutbox.self, from: raw)
        }

        func write(_ queue: ImportBatchOutbox) throws {
            let raw = try JSONEncoder().encode(queue)
            guard let sealed = try AES.GCM.seal(raw, using: key, authenticating: aad).combined else { throw FinanceError.corrupt }
            try sealed.write(to: file, options: .atomic)
        }
    }

    static func prepare(_ op: Journal.Operation, scope: FinanceSession.Scope, journal: Journal,
                        access: ImportSendAccess, existing: Self?) throws -> Self {
        guard let binding = op.command.walletImport?.sendBinding, access.version >= binding.minimumVersion,
              let key = access.keys[String(access.version)], op.command.changes.allSatisfy({ journal.heads[$0.txID] == op.id })
        else { throw FinanceError.denied }
        let count = (op.command.changes.count + 499) / 500
        let ids = existing.flatMap { $0.records.count == count + 1 ? $0.records.prefix(count).map(\.recordId) : nil }
        var payloads = try payloads(op.command, operation: op.id, scope: scope, journal: journal, finalIDs: ids)
        if let existing, existing.cancelling {
            let accepted = existing.records.count - 1
            guard (0...count).contains(accepted), existing.cursors.count >= accepted else { throw FinanceError.corrupt }
            let cancel = try cancellationBody(binding, operation: op.id, command: op.command.requestID)
            payloads = Array(payloads.prefix(accepted)) + [cancel]
        }
        if let existing {
            guard existing.binding == binding, existing.operation == op.id, existing.command == op.command.requestID,
                  existing.partCount == count, existing.records.count == payloads.count, existing.cursors.count <= payloads.count,
                  ids == nil || existing.cursors.count >= count,
                  Set(existing.records.map(\.recordId)).count == payloads.count,
                  Set(existing.cursors).count == existing.cursors.count, existing.cursors == existing.cursors.sorted(),
                  !existing.complete || !existing.uncertain,
                  existing.cursors.allSatisfy({ $0 > 0 }) else { throw FinanceError.corrupt }
            for index in existing.cursors.count..<payloads.count {
                let record = existing.records[index]
                guard let old = access.keys[record.envelope.keyVersion],
                      try record.open(owner: scope.owner, epoch: scope.epoch, key: old) == payloads[index]
                else { throw FinanceError.denied }
            }
            return existing
        }
        let records = try payloads.map {
            try FinanceRecord.seal($0, owner: scope.owner, epoch: scope.epoch, version: String(access.version), key: key)
        }
        return Self(binding: binding, operation: op.id, command: op.command.requestID, partCount: count, records: records)
    }

    func verifyHistory(_ op:Journal.Operation,scope:FinanceSession.Scope,journal:Journal,access:ImportSendAccess) throws {
        guard operation==op.id,command==op.command.requestID,binding==op.command.walletImport?.sendBinding,
              partCount==(op.command.changes.count+499)/500,records.count<=partCount+1,
              !records.isEmpty,cursors.count<=records.count,cursors==cursors.sorted(),Set(cursors).count==cursors.count,
              !complete || !uncertain else { throw FinanceError.corrupt }
        let ids=records.count==partCount+1 ? records.prefix(partCount).map(\.recordId):nil
        var expected=try Self.payloads(op.command,operation:operation,scope:scope,journal:journal,finalIDs:ids)
        if cancelling {
            guard cursors.count>=records.count-1 else { throw FinanceError.corrupt }
            expected=Array(expected.prefix(records.count-1))+[try Self.cancellationBody(binding,operation:operation,command:command)]
        } else if ids != nil && cursors.count<partCount { throw FinanceError.corrupt }
        guard expected.count==records.count else { throw FinanceError.corrupt }
        for (packet,body) in zip(records,expected) {
            guard let key=access.keys[packet.envelope.keyVersion],
                  try packet.open(owner:scope.owner,epoch:scope.epoch,key:key)==body else { throw FinanceError.corrupt }
        }
    }

    mutating func acknowledge(_ cursor: Int64) throws {
        guard cursor > (cursors.last ?? 0), cursors.count < records.count else { throw FinanceError.corrupt }
        cursors.append(cursor)
        uncertain = false
    }

    mutating func markUncertain() { uncertain = true }

    mutating func rotateMissing(scope: FinanceSession.Scope, access: ImportSendAccess) throws {
        guard !uncertain, cursors.count < records.count else { throw FinanceError.stale }
        let old = records[cursors.count]
        guard let version = Int64(old.envelope.keyVersion), version < access.version,
              let oldKey = access.keys[old.envelope.keyVersion], let key = access.keys[String(access.version)], oldKey != key
        else { throw FinanceError.denied }
        var clear = try old.open(owner: scope.owner, epoch: scope.epoch, key: oldKey)
        defer { clear.resetBytes(in: clear.indices) }
        records[cursors.count] = try FinanceRecord.seal(clear, owner: scope.owner, epoch: scope.epoch,
                                                       version: String(access.version), key: key)
        uncertain = false
    }

    mutating func addManifest(scope: FinanceSession.Scope, journal: Journal, access: ImportSendAccess) throws {
        guard !cancelling, cursors.count == partCount, records.count == partCount, let op = journal.history[command],
              op.id == operation, let key = access.keys[String(access.version)] else { throw FinanceError.stale }
        let data = try Self.payloads(op.command, operation: operation, scope: scope, journal: journal,
                                     finalIDs: records.map(\.recordId))
        guard data.count == partCount + 1, let manifest = data.last else { throw FinanceError.corrupt }
        records.append(try FinanceRecord.seal(manifest, owner: scope.owner, epoch: scope.epoch,
                                               version: String(access.version), key: key))
    }
}
#endif
