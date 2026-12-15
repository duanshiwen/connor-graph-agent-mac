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
    // nil means the archive predates refund reconciliation.
    let refunds: [String: String]?
    let pending: [String]?
    let active, sourceIndex: [String: String]
    let conflicts: Set<String>

    private struct Version: Decodable {
        let op_id, entity_id, command_id, book_id, kind: String
        let dependencies, parents: [String]
        let body: RecoveryPosting.Wire.Body
    }

    private struct Graph {
        var versions = [String: Version]()
        var children = [String: [String]]()
        var roots = [String: String]()
        var sources = [String: Source]()
        var active = [String: String]()
        var sourceIndex = [String: String]()
        var conflicts = Set<String>()
        var commands = Set<String>()

        mutating func add(_ row: Data, book: String, accounts: [String: AccountKind]) throws {
            let digest = try PostingDigests.archiveSource(row)
            let v = try JSONDecoder().decode(Version.self, from: row)
            let b = v.body
            guard v.book_id == book, v.dependencies.isEmpty, versions[v.op_id] == nil,
                  commands.insert(v.command_id).inserted, b.currency == .CNY, b.note != nil,
                  validDate(b.business_date), b.entries.count >= 2, let key = b.strong_key,
                  key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw FinanceError.invalid }
            var sum: Int64 = 0, positive: Int64 = 0
            for entry in b.entries {
                guard entry.account.utf8.allSatisfy({ $0 < 128 }), accounts[entry.account] != nil
                else { throw FinanceError.invalid }
                sum = try checked(Decimal(sum) + Decimal(entry.amount))
                if entry.amount > 0 { positive = try checked(Decimal(positive) + Decimal(entry.amount)) }
            }
            guard sum == 0 else { throw FinanceError.unbalanced }
            versions[v.op_id] = v
            if let parent = v.parents.first {
                children[parent, default: []].append(v.op_id)
            } else {
                guard roots.updateValue(v.op_id, forKey: v.entity_id) == nil else { throw FinanceError.invalid }
                if let previous = sources[key] {
                    guard previous.digest == digest else { throw FinanceError.corrupt }
                    if previous.operationID < v.op_id { return }
                }
                sources[key] = Source(operationID: v.op_id, digest: digest)
                sourceIndex[key] = v.entity_id
            }
        }

        mutating func resolve(_ pending: [String]) throws {
            guard pending.allSatisfy({ versions[$0] != nil }) else { throw FinanceError.invalid }
            var visited = 0
            for (entity, root) in roots {
                guard let key = versions[root]?.body.strong_key else { throw FinanceError.invalid }
                if sourceIndex[key] != entity {
                    guard children[root] == nil else { throw FinanceError.invalid }
                    visited += 1
                    continue
                }
                // Single-parent trees permit iterative traversal. Unreachable nodes
                // mean a missing root, missing parent or disconnected cycle.
                var stack = [root]
                var forked = false
                while let id = stack.popLast() {
                    guard let v = versions[id], v.entity_id == entity, v.body.strong_key == key
                    else { throw FinanceError.invalid }
                    visited += 1
                    let next = children[id] ?? []
                    guard next.isEmpty || v.kind != "posting.void" else { throw FinanceError.invalid }
                    if forked {
                        if next.isEmpty { conflicts.insert(id) }
                    } else if next.count != 1 {
                        if v.kind != "posting.void" { active[entity] = id }
                        forked = next.count > 1
                    }
                    stack.append(contentsOf: next)
                }
            }
            guard visited == versions.count else { throw FinanceError.invalid }
        }
    }

    private struct RefundCheck {
        private var available = [String: [String: Int64]]()
        private var claimed = [String: [String: Int64]]()
        private var matched = 0

        mutating func record(_ entity: String, entries: [Entry], accounts: [String: AccountKind],
                             links: [String: String]) throws {
            var positive: Int64 = 0
            let original = links[entity]
            if original != nil { matched += 1 }
            for entry in entries {
                let amount = entry.amount, id = entry.account
                if amount > 0 { positive = try checked(Decimal(positive) + Decimal(amount)) }
                if accounts[id] == .expense {
                    if let original {
                        guard amount < 0 else { throw FinanceError.invalid }
                        let current = claimed[original]?[id] ?? 0
                        claimed[original, default: [:]][id] = try checked(Decimal(current) - Decimal(amount))
                    } else {
                        guard amount > 0 else { throw FinanceError.invalid }
                        let current = available[entity]?[id] ?? 0
                        available[entity, default: [:]][id] = try checked(Decimal(current) + Decimal(amount))
                    }
                } else if original != nil {
                    guard amount > 0, accounts[id] == .asset || accounts[id] == .liability
                    else { throw FinanceError.invalid }
                }
            }
        }

        func verify(_ links: [String: String]) throws {
            guard matched == links.count else { throw FinanceError.invalid }
            for (original, amounts) in claimed {
                for (account, amount) in amounts {
                    guard let limit = available[original]?[account], amount <= limit
                    else { throw FinanceError.invalid }
                }
            }
        }
    }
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

    private static func header(owner: String, epoch: String, book: String, catalog: Bool, matched: Bool, versioned: Bool) throws -> Data {
        guard let user = Int64(owner), user > 0, String(user) == owner,
              let generation = Int64(epoch), generation > 0, String(generation) == epoch,
              validID(book) else { throw FinanceError.invalid }
        guard !matched || catalog, !versioned || matched else { throw FinanceError.invalid }
        let magic = versioned ? "CNFR0004" : matched ? "CNFR0003" : catalog ? "CNFR0002" : "CNFR0001"
        return Data("\(magic)\n\(owner)\n\(epoch)\n\(book)\n".utf8)
    }

    init(owner: String, epoch: String, book: String, history: [Data], accounts catalog: [String: AccountKind]? = nil,
         refunds: [String: String]? = nil, pending: [String]? = nil) throws {
        var header = try Self.header(owner: owner, epoch: epoch, book: book, catalog: catalog != nil,
                                     matched: refunds != nil, versioned: pending != nil)
        if let catalog {
            guard (1...4096).contains(catalog.count) else { throw FinanceError.invalid }
            for (id, kind) in catalog.sorted(by: { $0.key < $1.key }) {
                guard id.utf8.allSatisfy({ $0 < 128 }), Self.builtins[id] == kind || Self.validID(id)
                else { throw FinanceError.invalid }
                header.append(contentsOf: "\(id)=\(kind.rawValue)\n".utf8)
            }
            header.append(10)
        }
        self.refunds = refunds
        if let refunds {
            guard refunds.count <= 10000 else { throw FinanceError.invalid }
            for (refund, original) in refunds.sorted(by: { $0.key < $1.key }) {
                guard Self.validID(refund), Self.validID(original), refunds[original] == nil else { throw FinanceError.invalid }
                header.append(contentsOf: "\(refund)=\(original)\n".utf8)
            }
            header.append(10)
        }
        self.pending = pending
        if let pending {
            guard pending.count <= 10000 else { throw FinanceError.invalid }
            var last = ""
            for id in pending {
                guard Self.validID(id), id > last else { throw FinanceError.invalid }
                header.append(contentsOf: "\(id)\n".utf8)
                last = id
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
        var reconciliation = RefundCheck()
        var graph = Graph()
        for bytes in history {
            guard bytes.count <= 1 << 20 else { throw FinanceError.invalid }
            size += 4 * ((bytes.count + 2) / 3) + 1
            guard size <= Self.limit else { throw FinanceError.invalid }
            if pending != nil {
                try graph.add(bytes, book: book, accounts: accounts)
                continue
            }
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
                if let refunds {
                    try reconciliation.record(wire.entity_id, entries: body.entries, accounts: accounts, links: refunds)
                }
                index[key] = Source(operationID: wire.op_id, digest: posting.hashes.source)
            }
        }
        if let pending, let refunds {
            try graph.resolve(pending)
            index = graph.sources
            for (entity, id) in graph.active.sorted(by: { $0.key < $1.key }) {
                guard let entries = graph.versions[id]?.body.entries else { throw FinanceError.invalid }
                try reconciliation.record(entity, entries: entries, accounts: accounts, links: refunds)
                for entry in entries {
                    totals[entry.account] = try checked(Decimal(totals[entry.account, default: 0]) + Decimal(entry.amount))
                }
            }
        }
        if let refunds { try reconciliation.verify(refunds) }
        active = graph.active
        conflicts = graph.conflicts
        sourceIndex = graph.sourceIndex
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
                     catalog: Bool = false, matched: Bool = false, versioned: Bool = false) throws -> Self {
        let prefix = try header(owner: owner, epoch: epoch, book: book, catalog: catalog, matched: matched, versioned: versioned)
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
        var refunds = [String: String]()
        if matched {
            var last = ""
            while rest.first != 10 {
                guard refunds.count < 10000, rest.count >= 74, rest.prefix(74).last == 10,
                      rest.prefix(37).last == 61, let refund = String(data: rest.prefix(36), encoding: .ascii),
                      let original = String(data: rest.dropFirst(37).prefix(36), encoding: .ascii),
                      refund > last else { throw FinanceError.invalid }
                refunds[refund] = original
                last = refund
                rest = rest.dropFirst(74)
            }
            rest = rest.dropFirst()
        }
        var pending = [String]()
        if versioned {
            while rest.first != 10 {
                guard pending.count < 10000, rest.count >= 37, rest.prefix(37).last == 10,
                      let id = String(data: rest.prefix(36), encoding: .ascii) else { throw FinanceError.invalid }
                pending.append(id)
                rest = rest.dropFirst(37)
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
        return try Self(owner: owner, epoch: epoch, book: book, history: rows,
                        accounts: catalog ? accounts : nil, refunds: matched ? refunds : nil, pending: versioned ? pending : nil)
    }
}
