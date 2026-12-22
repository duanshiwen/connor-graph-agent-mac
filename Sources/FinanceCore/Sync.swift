import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct FinanceRecord: Codable, Equatable, Sendable {
    struct Envelope: Codable, Equatable, Sendable {
        let alg, keyVersion, nonce, ciphertext: String

        func checkSize() throws {
            let encoder=JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            guard ciphertext.utf8.count<=1_048_576,try encoder.encode(self).count<=1_048_576 else { throw FinanceError.overflow }
        }
    }

    let recordId: String
    let envelope: Envelope

    static func aad(owner: String, epoch: String, record: String, version: String) throws -> Data {
        guard let account = UInt64(owner), account > 0, String(account) == owner,
              let e = Int64(epoch), e > 0, String(e) == epoch,
              let v = Int64(version), v > 0, String(v) == version,
              let id = UUID(uuidString: record), record == id.uuidString.lowercased(),
              id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else { throw FinanceError.invalid }
        return try JSONEncoder().encode(["finance_v1", owner, epoch, record, version])
    }

    #if canImport(CryptoKit)
    static func seal(_ data: Data, owner: String, epoch: String, version: String, key: SymmetricKey) throws -> Self {
        guard key.bitCount == 256, !data.isEmpty, data.count <= 1_048_576 else { throw FinanceError.invalid }
        let id = financeID()
        let auth = try aad(owner: owner, epoch: epoch, record: id, version: version)
        let box = try AES.GCM.seal(data, using: key, authenticating: auth)
        let envelope = Envelope(alg: "A256GCM", keyVersion: version,
                                nonce: Data(box.nonce).base64EncodedString(),
                                ciphertext: (box.ciphertext + box.tag).base64EncodedString())
        try envelope.checkSize()
        return Self(recordId: id, envelope: envelope)
    }

    func open(owner: String, epoch: String, key: SymmetricKey) throws -> Data {
        try envelope.checkSize()
        guard key.bitCount == 256, envelope.alg == "A256GCM",
              let nonce = Data(base64Encoded: envelope.nonce), nonce.count == 12,
              let ct = Data(base64Encoded: envelope.ciphertext), ct.count > 16,
              nonce.base64EncodedString() == envelope.nonce, ct.base64EncodedString() == envelope.ciphertext
        else { throw FinanceError.corrupt }
        let auth = try Self.aad(owner: owner, epoch: epoch, record: recordId, version: envelope.keyVersion)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ct.dropLast(16), tag: ct.suffix(16))
        return try AES.GCM.open(box, using: key, authenticating: auth)
    }
    #endif
}

// The caller persists the whole next value together with ciphertext before acknowledging a page.
// Business activation is separate and belongs in the projection transaction.
struct FinanceInbox: Codable, Sendable {
    struct Item: Sendable, Codable, Equatable {
        let cursor: String
        let record: FinanceRecord
        var deviceId: String? = nil
    }
    enum State: String, Codable, Sendable {
        case received, missingKey, missingDependencies, quarantined, requiresUpgrade, stagedBlock, applied, conflict
        var complete: Bool { self == .applied || self == .conflict || self == .stagedBlock }
    }
    let owner, epoch: String
    private(set) var highWater: Int64 = 0
    private(set) var received: Int64 = 0
    private(set) var applied: Int64 = 0
    private(set) var items = [Int64: Item]()
    private(set) var states = [Int64: State]()
    // Cached inside the encrypted inbox only, for reprojecting accepted operations after key rotation.
    private var acceptedBodies: [Int64: Data]?
    private var recovery: PostingRecovery?
    #if FINANCE_ISOLATED_TESTS
    var isolatedBatches: [String: Data]?
    var deviceSlot: DeviceSlot?
    // Absence (including a legacy queue) is never permission to reissue a record.
    var neverOffered: Set<String>?
    var pendingEntities: [String:[FinanceRecord]]?
    var monthCuts: [String:[String:[[String]]]]?
    var entityReceipts: [String:[String:FrozenEntityEvidence.Receipt]]?

    func evidence(_ book: String, device: String) throws -> FrozenEntityEvidence? {
        var packets = pendingEntities?[book] ?? []
        let marks = (entityReceipts?[book] ?? [:]).values.sorted { $0.cursor < $1.cursor }
        let pending = Set(packets.map(\.recordId))
        for packet in packets {
            if let cursor = indices[packet.recordId] {
                guard let item = items[cursor], item.deviceId == device, item.record == packet else { throw FinanceError.corrupt }
            }
        }
        for mark in marks {
            guard mark.device == device else { throw FinanceError.denied }
            if mark.cursor <= received {
                guard let echo = items[mark.cursor], echo.deviceId == device, echo.record.recordId == mark.record
                else { throw FinanceError.corrupt }
                if mark.verified { packets.append(echo.record) }
            } else if mark.verified { throw FinanceError.corrupt }
            if !mark.verified && !pending.contains(mark.record) { throw FinanceError.corrupt }
        }
        guard !packets.isEmpty else { return nil }
        let result = try FrozenEntityEvidence(book: book, packets: packets, receipts: marks.isEmpty ? nil : marks)
        try result.verify(book, owner: owner, epoch: epoch)
        return result
    }
    var sourceChoices: [String: [ImportSourceReview.Choice]]?
    var hasPostingProjection: Bool { recovery != nil }
    #endif
    private var indices = [String: Int64]()
    #if FINANCE_ISOLATED_TESTS
    func validateReceipt(_ cursor: Int64, record: FinanceRecord, device: String) throws {
        guard cursor > 0 else { throw FinanceError.corrupt }
        if let known = indices[record.recordId], known != cursor { throw FinanceError.corrupt }
        if cursor <= received {
            guard let item = items[cursor], item.deviceId == device, item.record == record,
                  states[cursor] != .quarantined, states[cursor] != .conflict else { throw FinanceError.corrupt }
        }
    }
    #endif

    init(owner: String, epoch: String) {
        self.owner = owner
        self.epoch = epoch
    }

    mutating func receive(_ page: [Item], owner: String, epoch: String) throws {
        guard owner == self.owner, epoch == self.epoch else { throw FinanceError.denied }
        var candidate = self
        for item in page {
            guard let cursor = Int64(item.cursor), cursor > 0, String(cursor) == item.cursor else {
                throw FinanceError.invalid
            }
            if let old = candidate.items[cursor] {
                guard old == item else { throw FinanceError.corrupt }
                continue
            }
            guard cursor - 1 == candidate.received, candidate.indices[item.record.recordId] == nil else {
                throw FinanceError.stale
            }
            candidate.items[cursor] = item
            candidate.indices[item.record.recordId] = cursor
            candidate.states[cursor] = .received
            candidate.received = cursor
        }
        candidate.highWater = max(candidate.received, highWater)
        self = candidate
    }

    mutating func mark(_ cursor: Int64, as next: State) throws {
        guard let old = states[cursor], !old.complete || old == next else { throw FinanceError.stale }
        states[cursor] = next
        while applied < received && states[applied + 1]?.complete == true { applied += 1 }
    }
}

extension FinanceInbox {
    struct Progress: Equatable, Sendable {
        let received, highWater, processed: Int64
        let counts: [State: Int]
        var missing: Int64 { highWater - received }
    }

    func progress(owner: String, epoch: String) throws -> Progress {
        guard owner == self.owner, epoch == self.epoch else { throw FinanceError.denied }
        guard received == items.count, states.count == items.count, indices.count == items.count,
              received <= highWater, applied >= 0, applied <= received else { throw FinanceError.corrupt }
        var counts = [State: Int]()
        var contiguous: Int64 = 0
        for i in 0..<received {
            let cursor = i + 1
            guard let item = items[cursor], item.cursor == String(cursor), let status = states[cursor],
                  Self.validID(item.record.recordId), indices[item.record.recordId] == cursor,
                  item.deviceId.map(Self.validID) ?? false else { throw FinanceError.corrupt }
            counts[status, default: 0] += 1
            if contiguous == i && status.complete { contiguous = cursor }
        }
        guard contiguous == applied, acceptedBodies?.keys.allSatisfy({ states[$0] == .applied }) ?? true
        else { throw FinanceError.corrupt }
        return Progress(received: received, highWater: highWater, processed: contiguous, counts: counts)
    }

    struct Delivery: Codable {
        let cursor, deviceId, recordId: String
        let envelope: FinanceRecord.Envelope
    }

    struct Page: Codable {
        let records: [Delivery]
        let nextCursor, highWater: String
        let hasMore: Bool
    }

    private static func cursor(_ s: String) throws -> Int64 {
        guard let n = Int64(s), n >= 0, String(n) == s else { throw FinanceError.invalid }
        return n
    }

    private static func validID(_ s: String) -> Bool {
        guard let id = UUID(uuidString: s), id.uuidString.lowercased() == s else { return false }
        return id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2
    }

    mutating func accept(after: String, data: Data) throws {
        guard data.count <= 4 << 20 else { throw FinanceError.overflow }
        let page = try JSONDecoder().decode(Page.self, from: data)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        // Reject unrecognized transport fields rather than dropping them on retry.
        let wire = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let known = try JSONSerialization.jsonObject(with: encoder.encode(page)) as? NSDictionary
        guard wire == known else { throw FinanceError.unsupported }
        var at = try Self.cursor(after)
        let next = try Self.cursor(page.nextCursor), high = try Self.cursor(page.highWater)
        guard at <= received, at <= next, next <= high, page.hasMore == (next < high),
              page.records.count <= 100, !page.records.isEmpty || at == high,
              next <= received || received == highWater || high == highWater else { throw FinanceError.stale }
        let rows = try page.records.map { row -> Item in
            let n = try Self.cursor(row.cursor)
            guard n > 0, n - 1 == at, Self.validID(row.deviceId), Self.validID(row.recordId),
                  try encoder.encode(row.envelope).count <= 1 << 20 else { throw FinanceError.invalid }
            at = n
            let record = FinanceRecord(recordId: row.recordId, envelope: row.envelope)
            return Item(cursor: row.cursor, record: record, deviceId: row.deviceId)
        }
        guard at == next else { throw FinanceError.stale }
        let previous = received
        try receive(rows, owner: owner, epoch: epoch)
        if next > previous { highWater = high }
    }
}

extension FinanceInbox {
    mutating func restore(_ seed: Journal, keys: [String: SymmetricKey]) throws {
        #if FINANCE_ISOLATED_TESTS
        guard isolatedBatches == nil else { throw FinanceError.unsupported }
        #endif
        guard seed.history.isEmpty, seed.ledger.transactions.isEmpty, seed.pendingSeal.isEmpty else {
            throw FinanceError.invalid
        }
        if let recovery, recovery.journal.bookID != seed.bookID { throw FinanceError.denied }
        // A later page can introduce a lower canonical operation ID. Rebuild
        // deterministically in isolation and publish the complete projection only.
        var projection = PostingRecovery(journal: seed)
        var bodies = acceptedBodies ?? [:]
        applied = 0
        states = items.mapValues { _ in .received }
        var todo = [(Int64, RecoveryPosting)]()
        for cursor in items.keys.sorted() {
            guard states[cursor]?.complete == false, let record = items[cursor]?.record else { continue }
            guard record.envelope.alg == "A256GCM" else {
                try mark(cursor, as: .requiresUpgrade)
                continue
            }
            if let body = bodies[cursor] {
                todo.append((cursor, try RecoveryPosting(body)))
                continue
            }
            guard let key = keys[record.envelope.keyVersion] else {
                try mark(cursor, as: .missingKey)
                continue
            }
            do {
                let bytes = try record.open(owner: owner, epoch: epoch, key: key)
                todo.append((cursor, try RecoveryPosting(bytes)))
                bodies[cursor] = bytes
            } catch FinanceError.unsupported {
                try mark(cursor, as: .requiresUpgrade)
            } catch {
                try mark(cursor, as: .quarantined)
            }
        }
        todo.sort { $0.1.wire.op_id < $1.1.wire.op_id }
        while !todo.isEmpty {
            var pending = [(Int64, RecoveryPosting)]()
            for (cursor, posting) in todo {
                do {
                    if try projection.consume(posting) {
                        try mark(cursor, as: .applied)
                    } else {
                        try mark(cursor, as: .missingDependencies)
                        pending.append((cursor, posting))
                    }
                } catch FinanceError.unsupported {
                    try mark(cursor, as: .requiresUpgrade)
                } catch {
                    try mark(cursor, as: .quarantined)
                }
            }
            if pending.count == todo.count { break }
            todo = pending
        }
        acceptedBodies = bodies.filter { states[$0.key] == .applied }
        recovery = projection
    }

    // Only a complete isolated projection may be inspected for handoff.
    // This does not replace an active local book or touch unsent operations.
    var restoredAliases: [String: String] { applied == highWater ? recovery?.aliases ?? [:] : [:] }

    func restoredBook() throws -> Journal {
        guard received > 0, applied == highWater, received == highWater, let book = recovery?.journal else {
            throw FinanceError.stale
        }
        _ = try book.summary()
        return book
    }
}
