import Foundation

// CNFR0001 is an isolated audit view. Its history includes duplicate sources
// and cannot be used as an active Journal or an outbox.
struct PostingArchive {
    struct Source {
        let operationID, digest: String
    }
    let history: [Data]
    let sources: [String: Source]
    let balances: [String: Int64]
    private let prefix: Data
    private static let limit = 16 << 20

    private static func header(owner: String, epoch: String, book: String) throws -> Data {
        guard let user = Int64(owner), user > 0, String(user) == owner,
              let generation = Int64(epoch), generation > 0, String(generation) == epoch,
              let id = UUID(uuidString: book), id.uuidString.lowercased() == book,
              id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else { throw FinanceError.invalid }
        return Data("CNFR0001\n\(owner)\n\(epoch)\n\(book)\n".utf8)
    }

    init(owner: String, epoch: String, book: String, history: [Data]) throws {
        prefix = try Self.header(owner: owner, epoch: epoch, book: book)
        guard (1...10000).contains(history.count) else { throw FinanceError.invalid }
        var size = prefix.count
        var operations = Set<String>(), commands = Set<String>(), entities = Set<String>()
        var index = [String: Source]()
        var totals: [String: Int64] = ["food": 0, "bank": 0]
        for bytes in history {
            guard bytes.count <= 1 << 20 else { throw FinanceError.invalid }
            size += 4 * ((bytes.count + 2) / 3) + 1
            guard size <= Self.limit else { throw FinanceError.invalid }
            let posting = try RecoveryPosting(bytes)
            let wire = posting.wire, body = wire.body
            guard wire.book_id == book, wire.dependencies.isEmpty, body.currency == .CNY,
                  let key = body.strong_key, body.note != nil, body.original_tx_id == nil,
                  validDate(body.business_date), body.entries.count >= 2,
                  operations.insert(wire.op_id).inserted, commands.insert(wire.command_id).inserted,
                  entities.insert(wire.entity_id).inserted else { throw FinanceError.invalid }
            let previous = index[key]
            var sum: Int64 = 0
            for entry in body.entries {
                guard let value = totals[entry.account] else { throw FinanceError.invalid }
                sum = try checked(Decimal(sum) + Decimal(entry.amount))
                if previous == nil {
                    totals[entry.account] = try checked(Decimal(value) + Decimal(entry.amount))
                }
            }
            guard sum == 0 else { throw FinanceError.unbalanced }
            if let previous {
                guard previous.digest == posting.hashes.source else { throw FinanceError.corrupt }
            } else {
                index[key] = Source(operationID: wire.op_id, digest: posting.hashes.source)
            }
        }
        self.history = history
        sources = index
        balances = totals
    }

    func seal(material: String) throws -> Data {
        var payload = prefix
        for bytes in history {
            payload.append(bytes.base64EncodedData())
            payload.append(10)
        }
        return try BackupContainer.seal(payload, material: material)
    }

    static func open(_ archive: Data, material: String, owner: String, epoch: String, book: String) throws -> Self {
        let prefix = try header(owner: owner, epoch: epoch, book: book)
        let payload = try BackupContainer.open(archive, material: material)
        guard payload.starts(with: prefix), payload.last == 10 else { throw FinanceError.denied }
        var rest = payload.dropFirst(prefix.count)
        var rows = [Data]()
        while !rest.isEmpty {
            guard rows.count < 10000, let end = rest.firstIndex(of: 10),
                  end > rest.startIndex, end - rest.startIndex <= 1398104,
                  let row = Data(base64Encoded: rest[..<end]),
                  row.base64EncodedData() == rest[..<end] else { throw FinanceError.invalid }
            rows.append(row)
            rest = rest[(end+1)...]
        }
        return try Self(owner: owner, epoch: epoch, book: book, history: rows)
    }
}
