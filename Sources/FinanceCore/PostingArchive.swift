import Foundation

// CNFR is an isolated audit view. Its history includes duplicate sources
// and cannot be used as an active Journal or an outbox.
struct PostingArchive {
    struct Source {
        let operationID, digest: String
    }
    let history: [Data]
    let sources: [String: Source]
    let balances: [String: Int64]
    let accounts: [String: AccountKind]
    private static let builtins: [String: AccountKind] = [
        "bank": .asset, "cash": .asset, "receivable": .asset, "card": .liability,
        "opening": .equity, "adjustment": .equity, "salary": .income, "income": .income,
        "food": .expense, "shopping": .expense, "interest": .expense, "expense": .expense
    ]
    private let prefix: Data
    private static let limit = 16 << 20

    private static func validID(_ value: String) -> Bool {
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value else { return false }
        return id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2
    }

    private static func header(owner: String, epoch: String, book: String, catalog: Bool) throws -> Data {
        guard let user = Int64(owner), user > 0, String(user) == owner,
              let generation = Int64(epoch), generation > 0, String(generation) == epoch,
              validID(book) else { throw FinanceError.invalid }
        let magic = catalog ? "CNFR0002" : "CNFR0001"
        return Data("\(magic)\n\(owner)\n\(epoch)\n\(book)\n".utf8)
    }

    init(owner: String, epoch: String, book: String, history: [Data], accounts catalog: [String: AccountKind]? = nil) throws {
        var header = try Self.header(owner: owner, epoch: epoch, book: book, catalog: catalog != nil)
        if let catalog {
            guard (1...4096).contains(catalog.count) else { throw FinanceError.invalid }
            for (id, kind) in catalog.sorted(by: { $0.key < $1.key }) {
                guard id.utf8.allSatisfy({ $0 < 128 }), Self.builtins[id] == kind || Self.validID(id)
                else { throw FinanceError.invalid }
                header.append(contentsOf: "\(id)=\(kind.rawValue)\n".utf8)
            }
            header.append(10)
        }
        accounts = catalog ?? ["food": .expense, "bank": .asset]
        prefix = header
        guard (1...10000).contains(history.count) else { throw FinanceError.invalid }
        var size = prefix.count
        var operations = Set<String>(), commands = Set<String>(), entities = Set<String>()
        var index = [String: Source]()
        var totals = accounts.mapValues { _ in Int64.zero }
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
                guard entry.account.utf8.allSatisfy({ $0 < 128 }), let value = totals[entry.account]
                else { throw FinanceError.invalid }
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

    static func open(_ archive: Data, material: String, owner: String, epoch: String, book: String,
                     catalog: Bool = false) throws -> Self {
        let prefix = try header(owner: owner, epoch: epoch, book: book, catalog: catalog)
        let payload = try BackupContainer.open(archive, material: material)
        guard payload.starts(with: prefix), payload.last == 10 else { throw FinanceError.denied }
        var rest = payload.dropFirst(prefix.count)
        var accounts = [String: AccountKind]()
        if catalog {
            var last = ""
            while rest.first != 10 {
                guard accounts.count < 4096, let end = rest.prefix(47).firstIndex(of: 10),
                      let line = String(data: rest[..<end], encoding: .ascii),
                      let separator = line.firstIndex(of: "="),
                      let kind = AccountKind(rawValue: String(line[line.index(after: separator)...]))
                else { throw FinanceError.invalid }
                let id = String(line[..<separator])
                guard id > last else { throw FinanceError.invalid }
                accounts[id] = kind
                last = id
                rest = rest[(end+1)...]
            }
            rest = rest.dropFirst()
        }
        var rows = [Data]()
        while !rest.isEmpty {
            guard rows.count < 10000, let end = rest.firstIndex(of: 10),
                  end > rest.startIndex, end - rest.startIndex <= 1398104,
                  let row = Data(base64Encoded: rest[..<end]),
                  row.base64EncodedData() == rest[..<end] else { throw FinanceError.invalid }
            rows.append(row)
            rest = rest[(end+1)...]
        }
        return try Self(owner: owner, epoch: epoch, book: book, history: rows, accounts: catalog ? accounts : nil)
    }
}
