import CryptoKit
import Foundation

struct BackupSummary: Sendable, Equatable {
    let epoch: String
    let olderEpoch: Bool
    let currency: Currency
    var frozenReview: Int64?
    var frozenInputCount = 0
    var dispatchCount=0
    var dispatchReceipts=0
    var frozenCount = 0
    var frozenVerified = 0
    var frozenAwaiting = 0
    mutating func include(_ evidence: FrozenEntityEvidence?) {
        dispatchCount=evidence?.dispatch?.count ?? 0
        dispatchReceipts=evidence?.dispatch?.filter { $0.cursor != nil }.count ?? 0
        frozenCount = evidence?.packets.count ?? 0
        frozenReview = evidence?.audit?.reviewed
        frozenInputCount = evidence?.audit?.inputs.count ?? 0
        frozenVerified = evidence?.receipts?.filter { $0.verified }.count ?? 0
        frozenAwaiting = (evidence?.receipts?.count ?? 0) - frozenVerified
    }
    let operationCount, postingCount, pendingCount: Int
    let timeline: [HistoryItem]
    let outstanding: [String: Int64]
    let reviewClaims: Bool
    let positions: [HoldingValue]
    let costMismatch: Bool

    struct HistoryItem: Equatable, Sendable, Identifiable {
        let id, action: String
        let date: Date
        let changes, reversals: Int
        let pending: Bool

        static func label(_ command: Mutation) -> String {
            if command.bankPair != nil { return command.changes.first?.replacement == nil ? "撤回内部转账" : "内部转账配对" }
            if command.paymentStatus != nil { return "核对支付状态" }
            if let investment = command.investment {
                switch investment.trade?.kind {
                case .buy: return "买入"
                case .sell: return "卖出"
                case .dividend: return "股息"
                case nil: return "持仓报价"
                }
            }
            if command.claims != nil { return "报销分摊" }
            if command.originalLink != nil { return "原件关联变更" }
            if command.withdrawal != nil { return "批次撤回" }
            if command.walletImport != nil { return "批次导入" }
            if command.bankEvidence != nil { return "银行来源变更" }
            if command.account != nil { return "账户" }
            if command.reconciliation != nil || command.adjustment != nil { return "余额核对" }
            if command.savings != nil { return "储蓄分配" }
            if command.schedule != nil { return "付款计划" }
            if command.scenario != nil { return "现金情景" }
            if command.budget != nil { return "预算" }
            if command.observation != nil { return "自选" }
            if command.preferences != nil { return "偏好" }
            if command.report != nil { return "月报" }
            return "流水变更"
        }
    }
    let missingDocuments: [String]
    let originalIDs: [String]?
    let missingSourceKey, missingMappings: Bool
    let mappings: [Journal.SavedMapping]
    let netAssets: Int64?
    // Recomputed after replay, never accepted as transport permissions or a live queue.
    let sources: [String: [String]]
    let bankTargets: [String: String]
    let detached, unresolved, pendingOperations, historicalMissing: [String]

    init(journal: Journal, sourceAvailable: Bool, epoch: String, olderEpoch: Bool, originalIDs: [String]? = nil) throws {
        self.originalIDs = originalIDs
        self.epoch = epoch
        self.olderEpoch = olderEpoch
        currency = journal.ledger.currency
        operationCount = journal.history.count
        postingCount = journal.ledger.transactions.count
        pendingCount = journal.pendingSeal.count
        missingSourceKey = !sourceAvailable
        mappings = journal.savedMappings
        missingMappings = journal.importBatches.contains { $0.command.walletImport?.savedMapping == nil }
        let claims = journal.claimRevisionID.flatMap { journal.history[$0]?.command.claims?.claims } ?? []
        missingDocuments = Set(claims.flatMap(\.documents)).union(journal.originalLinks.keys)
            .union(journal.transferFiles.map { $0.original }).union(journal.investments.compactMap { $0.source?.original }).subtracting(journal.retiredOriginalIDs ?? []).subtracting(originalIDs ?? []).sorted()
        var index = [String: [String]](), postings = [String: Posting]()
        for row in journal.ledger.transactions {
            guard postings.updateValue(row, forKey: row.id) == nil else { throw FinanceError.corrupt }
            if let key = row.strong_key { index[key, default: []].append(row.id) }
        }
        sources = index.mapValues { $0.sorted() }
        var matched = [String: String](), unlinked = [String](), review = [String]()
        for (key, proof) in journal.bankRecords {
            guard let target = proof.target else { unlinked.append(key); continue }
            if proof.matches(postings[target], in: journal) { matched[key] = target }
            else { review.append(key) }
        }
        bankTargets = matched
        detached = unlinked.sorted()
        unresolved = review.sorted()
        pendingOperations = journal.pendingSeal
        var historical = Set<String>()
        for operation in journal.history.values {
            if let link = operation.command.originalLink { historical.insert(link.document) }
            for claim in operation.command.claims?.claims ?? [] { historical.formUnion(claim.documents) }
        }
        historicalMissing = historical.subtracting(journal.retiredOriginalIDs ?? []).subtracting(originalIDs ?? []).subtracting(missingDocuments).sorted()
        let pending = Set(journal.pendingSeal)
        timeline = journal.history.values.sorted { ($0.sequence ?? 0, $0.id) < ($1.sequence ?? 0, $1.id) }
            .map { op in HistoryItem(id: op.id, action: HistoryItem.label(op.command), date: op.time,
                                    changes: op.command.changes.count, reversals: op.reversals.count,
                                    pending: pending.contains(op.id)) }
        let reviewState = try journal.currentClaims(available: Set(originalIDs ?? []))
        reviewClaims = !reviewState.staleTransactions.isEmpty
        outstanding = reviewClaims ? [:] : reviewState.balances.mapValues(\.outstanding)
        let summary = try journal.summary()
        netAssets = summary.netAssets
        let end = "9999-12-30"
        positions = try journal.investedHoldings(through: end).map { holding in
            try Holding(key: holding.key, unitScale: holding.unitScale, events: holding.events, price: nil).project(through: end)
        }
        costMismatch = Dictionary(grouping: positions, by: { $0.key.account }).contains { account, group in
            group.reduce(Decimal.zero) { $0 + Decimal($1.cost) } != Decimal(summary.balances[account] ?? 0)
        }
    }
}

// This payload is encoded only inside CNFB0001. No session, Keychain data,
// device credentials, approvals, file handles or resume tokens are included.
// The archive authenticates this ordered evidence. It carries no sending credentials.
struct FrozenEntityEvidence: Codable, Equatable, Sendable {
    let book: String
    let packets: [FinanceRecord]
    struct Receipt: Codable, Equatable, Sendable {
        let device: String
        let record: String
        let cursor: Int64
        let verified: Bool
    }
    struct Audit: Codable, Equatable, Sendable {
        struct Input: Codable, Equatable, Sendable {
            let record: String
            let body: Data
        }
        let inputs: [Input]
        let reviewed: Int64?
        var localChanges: [Data]? = nil
        var monthCuts: [String:[[String]]]? = nil
    }
    // Archive-only rows. They are never read by live outbox stores.
    struct Dispatch:Codable,Equatable,Sendable {
        let operation,device,kind,stage:String
        let index:Int
        let record:FinanceRecord
        let cursor:Int64?
    }
    let dispatch:[Dispatch]?
    let audit: Audit?
    let receipts: [Receipt]?
    let digest: Data

    init(book: String, packets: [FinanceRecord], receipts: [Receipt]? = nil, audit: Audit? = nil, dispatch:[Dispatch]?=nil) throws {
        self.dispatch=dispatch
        self.audit = audit
        self.receipts = receipts
        self.book = book
        self.packets = packets
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var bytes = try encoder.encode(packets)
        if let receipts { bytes.append(try encoder.encode(receipts)) }
        if let audit { bytes.append(try encoder.encode(audit)) }
        if let dispatch { bytes.append(try encoder.encode(dispatch)) }
        digest = Data(SHA256.hash(data: bytes))
    }

    func verify(_ expected: String, owner: String, epoch: String) throws {
        guard book == expected, packets.count <= 4096, !packets.isEmpty || audit != nil || dispatch != nil,
              Set(packets.map(\.recordId)).count == packets.count,
              try FrozenEntityEvidence(book: book, packets: packets, receipts: receipts, audit: audit,dispatch:dispatch) == self else { throw FinanceError.corrupt }
        if let audit {
            guard (1...16384).contains(audit.inputs.count),
                  Set(audit.inputs.map(\.record)).count == audit.inputs.count else { throw FinanceError.corrupt }
            #if !FINANCE_ISOLATED_TESTS
            throw FinanceError.denied
            #endif
        }
        if let receipts {
            var ids = Set(packets.map(\.recordId)), cursors = Set<Int64>()
            guard !receipts.isEmpty else { throw FinanceError.corrupt }
            for mark in receipts {
                guard UUID(uuidString: mark.device)?.uuidString.lowercased() == mark.device,
                      ids.remove(mark.record) != nil, mark.cursor > 0, cursors.insert(mark.cursor).inserted
                else { throw FinanceError.corrupt }
            }
        }
        if let dispatch {
            #if FINANCE_ISOLATED_TESTS
            guard (1...16384).contains(dispatch.count) else { throw FinanceError.corrupt }
            var identities=Set(packets.map(\.recordId)),slots=Set<String>()
            var cursors=Set((receipts ?? []).map(\.cursor))
            for row in dispatch {
                guard UUID(uuidString:row.device)?.uuidString.lowercased()==row.device,
                      UUID(uuidString:row.operation)?.uuidString.lowercased()==row.operation,
                      identities.insert(row.record.recordId).inserted,
                      slots.insert(row.operation+"/"+String(row.index)).inserted,
                      (row.kind=="posting" && row.index==0 && PostingOutbox.Stage(rawValue:row.stage) != nil) ||
                      (["import","cancel"].contains(row.kind) && (0...20).contains(row.index) && ["receipt","sealed","attempted"].contains(row.stage)),
                      (row.cursor != nil)==["receipt","verified"].contains(row.stage) else { throw FinanceError.corrupt }
                if let cursor=row.cursor {
                    guard cursor>0,cursors.insert(cursor).inserted else { throw FinanceError.corrupt }
                }
            }
            #else
            throw FinanceError.denied
            #endif
        }
        var seen=Set<String>()
        for record in packets+(dispatch ?? []).map(\.record) {
            let box = record.envelope
            try box.checkSize()
            _ = try FinanceRecord.aad(owner: owner, epoch: epoch, record: record.recordId, version: box.keyVersion)
            guard box.alg == "A256GCM",seen.insert(box.keyVersion+"|"+box.nonce).inserted,
                  let nonce = Data(base64Encoded: box.nonce), nonce.count == 12,nonce.base64EncodedString()==box.nonce,
                  let bytes = Data(base64Encoded: box.ciphertext), bytes.count > 16,
                  bytes.base64EncodedString() == box.ciphertext else { throw FinanceError.corrupt }
        }
    }
}

struct AppleBackup: Codable {
    let frozen: FrozenEntityEvidence?
    let original_retirements:[[String]]?
    private let schema, user, epoch, status: String
    let journal: Journal
    private let sourceKey: Data?
    #if FINANCE_ISOLATED_TESTS
    var branchSource: Data? { sourceKey }
    #endif
    private let missingDocuments: [String]
    private let missingMappings: Bool
    // Absent in legacy archives, whose manifest accumulated every claim revision.
    private let documentIndexVersion: Int?

    init(scope: FinanceSession.Scope, journal: Journal, sourceKey: SymmetricKey?, frozen: FrozenEntityEvidence? = nil, retirements:[[String]]? = nil) throws {
        self.original_retirements=retirements
        self.frozen = frozen
        try frozen?.verify(journal.bookID, owner: scope.owner, epoch: scope.epoch)
        guard let owner = Int64(scope.owner), owner > 0, String(owner) == scope.owner,
              sourceKey == nil || sourceKey?.bitCount == 256 else { throw FinanceError.invalid }
        self.schema = "connor.apple.journal.v1"
        documentIndexVersion = 2
        user = scope.owner
        epoch = scope.epoch
        self.journal = journal
        self.sourceKey = sourceKey?.withUnsafeBytes { Data($0) }
        let summary = try BackupSummary(journal: journal, sourceAvailable: sourceKey != nil,
                                        epoch: scope.epoch, olderEpoch: false)
        missingDocuments = summary.missingDocuments
        missingMappings = summary.missingMappings
        status = missingDocuments.isEmpty && !missingMappings && sourceKey != nil ? "journal_only" : "partial"
    }

    func inspect(scope: FinanceSession.Scope) throws -> BackupSummary {
        guard schema == "connor.apple.journal.v1", user == scope.owner,
              let owner = Int64(user), owner > 0, String(owner) == user,
              let archived = Int64(epoch), archived > 0, String(archived) == epoch,
              let current = Int64(scope.epoch), archived <= current,
              sourceKey == nil || sourceKey?.count == 32 else { throw FinanceError.denied }
        #if FINANCE_ISOLATED_TESTS
        for row in original_retirements ?? [] {
            let marker=try OriginalRetirement.decode(JSONEncoder().encode(row))
            guard marker.owner==user,marker.epoch==epoch,marker.book==journal.bookID else {throw FinanceError.denied}
        }
        #endif
        try frozen?.verify(journal.bookID, owner: user, epoch: epoch)
        let rebuilt = try journal.verifiedReplay()
        if let rows=frozen?.dispatch {
            let ids=Set(rebuilt.history.values.map(\.id))
            guard rows.allSatisfy({ ids.contains($0.operation) }) else { throw FinanceError.corrupt }
        }
        for side in rebuilt.transferFiles {
            guard let sourceKey else { throw FinanceError.corrupt }
            try side.verify(SymmetricKey(data:sourceKey))
        }
        for op in rebuilt.history.values {
            if let item=op.command.paymentStatus {
                guard let sourceKey,item.proof==PaymentStatus.proof(item.key,source:SymmetricKey(data:sourceKey))
                else { throw FinanceError.corrupt }
            }
        }
        for row in rebuilt.ledger.transactions {
            if let proof=row.refundHold?.sourceProof {
                guard let sourceKey,let key=row.strong_key,
                      proof==StatementCSV.RefundCandidate.proof(key,source:SymmetricKey(data:sourceKey))
                else { throw FinanceError.corrupt }
            }
        }
        for operation in rebuilt.importBatches {
            guard let receipt = operation.command.walletImport, let map = receipt.savedMapping else { continue }
            guard map.valid(in: rebuilt) else { throw FinanceError.corrupt }
            if let sourceKey, try map.digest(using: SymmetricKey(data: sourceKey)) != receipt.mapping {
                throw FinanceError.corrupt
            }
        }
        var summary = try BackupSummary(journal: rebuilt, sourceAvailable: sourceKey != nil,
                                        epoch: epoch, olderEpoch: archived < current)
        #if FINANCE_ISOLATED_TESTS
        try frozen?.audit?.verify(journal)
        #endif
        summary.include(frozen)
        let expected: [String]
        switch documentIndexVersion {
        case nil:
            let historical = rebuilt.history.values.flatMap { $0.command.claims?.claims ?? [] }
            expected = Set(historical.flatMap(\.documents)).union(rebuilt.originalLinks.keys)
                .union(rebuilt.transferFiles.map { $0.original }).union(rebuilt.investments.compactMap { $0.source?.original }).sorted()
        case 2: expected = summary.missingDocuments
        default: throw FinanceError.unsupported
        }
        guard expected == missingDocuments, summary.missingMappings == missingMappings,
              status == (missingDocuments.isEmpty && !missingMappings && sourceKey != nil ? "journal_only" : "partial")
        else { throw FinanceError.corrupt }
        return summary
    }
}
