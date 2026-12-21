#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

struct ImportBatchEvent: Sendable {
    struct Header: Equatable, Codable, Sendable {
        let book, batch, operation, command: String
    }

    struct Descriptor: Equatable, Codable, Sendable {
        let digest: String
        let count: Int
        let total: Int64
    }

    struct Part: Equatable, Codable, Sendable {
        let descriptor: Descriptor
        let rows: [Posting]
    }

    enum Payload: Sendable {
        case part(Int, Part)
        case commit([Descriptor], [String]?)
        case cancel
    }

    let header: Header
    let payload: Payload

    private static func id(_ text: String) -> Bool {
        guard let uuid = UUID(uuidString: text) else { return false }
        return uuid.uuidString.lowercased() == text && uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
    }

    private static func digest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func account(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func add(_ value: Int64, to total: inout Int64) throws {
        guard value > 0, value <= Int64.max - total else { throw FinanceError.overflow }
        total += value
    }

    init(_ data: Data) throws {
        guard data.count <= 1 << 20, data.first != nil, data.allSatisfy({ $0 < 128 && $0 != 0 }),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FinanceError.invalid }
        // This closed profile has one flat object and no allowed scalar contains
        // a colon. Counting separators catches duplicate keys before projection,
        // even when a repeated key is escaped in the incoming JSON.
        let compact = data.filter { ![9, 10, 13, 32].contains($0) }
        guard compact.filter({ $0 == 58 }).count == obj.count,
              compact.range(of: Data(",}".utf8)) == nil, compact.range(of: Data(",]".utf8)) == nil
        else { throw FinanceError.invalid }
        let common: Set<String> = ["kind", "schema_version", "rules_version", "currency", "book_id",
                                   "batch_id", "op_id", "command_id"]
        guard obj["schema_version"] as? String == "1", obj["rules_version"] as? String == "1",
              obj["currency"] as? String == "CNY", let kind = obj["kind"] as? String,
              let book = obj["book_id"] as? String, let batch = obj["batch_id"] as? String,
              let op = obj["op_id"] as? String, let command = obj["command_id"] as? String,
              [book, batch, op, command].allSatisfy(Self.id), Set([book, batch, op, command]).count == 4
        else { throw FinanceError.unsupported }
        header = Header(book: book, batch: batch, operation: op, command: command)
        var total: Int64 = 0
        switch kind {
        case "import.cancel":
            guard Set(obj.keys) == common else { throw FinanceError.invalid }
            payload = .cancel
        case "import.part":
            guard Set(obj.keys) == common.union(["index", "rows", "digest"]),
                  let text = obj["index"] as? String, let index = Int(text), String(index) == text, (0..<100).contains(index),
                  let rows = obj["rows"] as? [[String]], (1...500).contains(rows.count),
                  let hash = obj["digest"] as? String, Self.digest(hash),
                  SHA256.hash(data: try JSONEncoder().encode(rows)).map({ String(format: "%02x", $0) }).joined() == hash
            else { throw FinanceError.invalid }
            let postings = try rows.map { row -> Posting in
                guard row.count == 6, Self.id(row[0]), validDate(row[1]), row[1] < "9999-12-31", Self.digest(row[2]),
                      Self.account(row[3]), Self.account(row[4]), row[3] != row[4],
                      let amount = Int64(row[5]), String(amount) == row[5] else { throw FinanceError.invalid }
                try Self.add(amount, to: &total)
                return try Posting(id: row[0], business_date: row[1],
                                   entries: [Entry(row[3], amount), Entry(row[4], -amount)], strong_key: row[2])
            }
            let descriptor = Descriptor(digest: hash, count: rows.count, total: total)
            payload = .part(index, Part(descriptor: descriptor, rows: postings))
        case "import.commit":
            let required = common.union(["parts", "count", "total"])
            guard Set(obj.keys) == required || Set(obj.keys) == required.union(["record_ids"]),
                  let values = obj["parts"] as? [[String]], (1...100).contains(values.count) else { throw FinanceError.invalid }
            var count = 0
            let descriptors = try values.enumerated().map { index, row -> Descriptor in
                guard row.count == 4, row[0] == String(index), Self.digest(row[1]),
                      let n = Int(row[2]), String(n) == row[2], (1...500).contains(n),
                      let amount = Int64(row[3]), String(amount) == row[3], amount >= Int64(n)
                else { throw FinanceError.invalid }
                count += n
                try Self.add(amount, to: &total)
                return Descriptor(digest: row[1], count: n, total: amount)
            }
            guard count <= 10_000, obj["count"] as? String == String(count),
                  obj["total"] as? String == String(total) else { throw FinanceError.invalid }
            let ids = obj["record_ids"] as? [String]
            if let ids {
                guard ids.count == descriptors.count, ids.allSatisfy(Self.id), Set(ids).count == ids.count,
                      Set(ids).isDisjoint(with: [book, batch, op, command])
                else { throw FinanceError.invalid }
            } else {
                // Only the exact original import-batch-v1 synthetic vector is
                // grandfathered. Fingerprint its four IDs and ordered tuples.
                let legacy = ([book, batch, op, command] + values.flatMap { $0 }).joined(separator: "\n")
                guard obj["record_ids"] == nil,
                      SHA256.hash(data: Data(legacy.utf8)).map({ String(format: "%02x", $0) }).joined() ==
                        "7b6c6f433aa0415b62f320ac0d73a7785220898fa179a0974daeea9473f989dc"
                else { throw FinanceError.invalid }
            }
            payload = .commit(descriptors, ids)
        default: throw FinanceError.unsupported
        }
    }
}

struct ImportBatchProjection: Codable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting, missing([Int]), committed, cancelled
    }

    private struct Batch: Codable, Sendable {
        let header: ImportBatchEvent.Header
        var parts = [Int: ImportBatchEvent.Part]()
        var manifest: [ImportBatchEvent.Descriptor]?
        var recordIDs: [String]?
        var receivedIDs: [Int: String]?
        var cancelled = false

        var status: Status {
            if cancelled { return .cancelled }
            guard let manifest else { return .waiting }
            let gaps = manifest.indices.filter { parts[$0] == nil }
            return gaps.isEmpty ? .committed : .missing(gaps)
        }
    }

    private var batches = [String: Batch]()
    private(set) var journal: Journal

    init(seed: Journal) throws {
        guard seed.ledger.currency == .CNY, seed.history.isEmpty, seed.ledger.transactions.isEmpty,
              seed.pendingSeal.isEmpty else { throw FinanceError.denied }
        journal = try seed.verifiedReplay()
    }

    func status(_ id: String) -> Status? { batches[id]?.status }

    // Reconstruct the only admissible local command from the authenticated
    // committed projection. Never accept rows or a revision from a caller.
    func candidate(_ id: String, local: Journal, sourceKey: SymmetricKey) throws -> (Mutation, String) {
        guard sourceKey.bitCount == 256, let batch = batches[id], batch.status == .committed,
              let manifest = batch.manifest, let actual = batch.recordIDs,
              actual.count == manifest.count, actual.enumerated().allSatisfy({ batch.receivedIDs?[$0.offset] == $0.element }),
              batch.header.book == local.bookID,
              let op = journal.history[batch.header.command], op.id == batch.header.operation,
              !op.command.changes.isEmpty, local.pendingSeal.isEmpty else { throw FinanceError.denied }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = try encoder.encode(batch.header)
        let ids = try batch.recordIDs.map { try encoder.encode($0) } ?? Data()
        let digest = SHA256.hash(data: header + (try encoder.encode(manifest)) + ids).map { String(format: "%02x", $0) }.joined()
        let tag = Data(HMAC<SHA256>.authenticationCode(for: Data("import-batch-v1/".utf8) + header, using: sourceKey))
        let existing = local.history[op.command.requestID]
        let revision = existing?.command.walletImport?.revision ?? local.history.count
        var command = op.command
        command.walletImport = WalletReceipt(fileHash: digest, version: "import-batch-v1", mapping: tag, revision: revision,
                                             added: Array(1...command.changes.count), importBatch: id)
        if let existing {
            guard existing.id == op.id, existing.command == command else { throw FinanceError.duplicate }
        } else {
            let keys = Set(command.changes.compactMap { $0.replacement?.strong_key })
            guard keys.count == command.changes.count,
                  command.changes.allSatisfy({ local.heads[$0.txID] == nil }),
                  !local.history.values.contains(where: { previous in
                      previous.id == op.id || previous.command.walletImport?.importBatch == id ||
                          previous.command.changes.contains(where: { $0.replacement?.strong_key.map(keys.contains) == true })
                  }) else { throw FinanceError.duplicate }
        }
        return (command, op.id)
    }

    mutating func consume(_ event: ImportBatchEvent, recordID: String? = nil) throws -> Status {
        let h = event.header
        guard h.book == journal.bookID else { throw FinanceError.denied }
        var batch = batches[h.batch] ?? Batch(header: h)
        guard batch.header == h,
              !batches.values.contains(where: { $0.header.batch != h.batch &&
                  ($0.header.command == h.command || $0.header.operation == h.operation) })
        else { throw FinanceError.corrupt }
        switch event.payload {
        case .cancel:
            guard batch.manifest == nil else { throw FinanceError.stale }
            batch.parts = [:]
            batch.receivedIDs = nil
            batch.cancelled = true
        case let .part(index, part):
            // A validated late block cannot reactivate a cancelled batch or stall the cursor.
            if batch.cancelled { return .cancelled }
            if let prior = batch.parts[index] {
                guard prior == part, batch.receivedIDs?[index] == recordID else { throw FinanceError.corrupt }
                return batch.status
            }
            if let recordID {
                guard batch.receivedIDs?.values.contains(recordID) != true else { throw FinanceError.corrupt }
                if batch.receivedIDs == nil { batch.receivedIDs = [:] }
                batch.receivedIDs?[index] = recordID
            }
            batch.parts[index] = part
        case .commit(let manifest, let ids):
            guard !batch.cancelled else { throw FinanceError.stale }
            if let prior = batch.manifest {
                guard prior == manifest, batch.recordIDs == ids else { throw FinanceError.corrupt }
                return batch.status
            }
            batch.manifest = manifest
            batch.recordIDs = ids
        }
        var tx = Set<String>(), sources = Set<String>(), changes = [Revision]()
        var sum: Int64 = 0
        for index in batch.parts.keys.sorted() {
            guard let part = batch.parts[index] else { throw FinanceError.corrupt }
            if let manifest = batch.manifest {
                guard manifest.indices.contains(index), manifest[index] == part.descriptor else { throw FinanceError.corrupt }
                if let ids = batch.recordIDs {
                    guard ids.indices.contains(index), batch.receivedIDs?[index] == ids[index]
                    else { throw FinanceError.corrupt }
                }
            }
            try ImportBatchEvent.add(part.descriptor.total, to: &sum)
            guard changes.count + part.rows.count <= 10_000 else { throw FinanceError.overflow }
            for posting in part.rows {
                guard let source = posting.strong_key, tx.insert(posting.id).inserted, sources.insert(source).inserted,
                      posting.entries.count == 2, journal.ledger.accounts[posting.entries[0].account] == .expense,
                      journal.ledger.accounts[posting.entries[1].account] == .asset else { throw FinanceError.invalid }
                changes.append(Revision(txID: posting.id, parent: nil, replacement: posting))
            }
        }
        if batch.status == .committed {
            var candidate = journal
            let command = Mutation(requestID: h.command, bookID: h.book, currency: .CNY, changes: changes)
            _ = try candidate.apply(command, sync: false, operationID: h.operation)
            journal = candidate
        }
        batches[h.batch] = batch
        return batch.status
    }
}
#endif
