import CryptoKit
import Foundation

struct BackupSummary: Sendable, Equatable {
    let epoch: String
    let olderEpoch: Bool
    let currency: Currency
    let operationCount, postingCount, pendingCount: Int
    let missingDocuments: [String]
    let originalIDs: [String]?
    let missingSourceKey, missingMappings: Bool
    let netAssets: Int64?

    init(journal: Journal, sourceAvailable: Bool, epoch: String, olderEpoch: Bool, originalIDs: [String]? = nil) throws {
        self.originalIDs = originalIDs
        self.epoch = epoch
        self.olderEpoch = olderEpoch
        currency = journal.ledger.currency
        operationCount = journal.history.count
        postingCount = journal.ledger.transactions.count
        pendingCount = journal.pendingSeal.count
        missingSourceKey = !sourceAvailable
        // The current journal persists mapping digests and document IDs,
        // not recoverable mappings or full original files.
        missingMappings = journal.history.values.contains { $0.command.walletImport != nil }
        let claims = journal.claimRevisionID.flatMap { journal.history[$0]?.command.claims?.claims } ?? []
        missingDocuments = Set(claims.flatMap(\.documents)).union(journal.originalLinks.keys).subtracting(originalIDs ?? []).sorted()
        netAssets = try journal.summary().netAssets
    }
}

// This payload is encoded only inside CNFB0001. No session, Keychain data,
// device credentials, approvals, file handles or resume tokens are included.
struct AppleBackup: Codable {
    private let schema, user, epoch, status: String
    let journal: Journal
    private let sourceKey: Data?
    private let missingDocuments: [String]
    private let missingMappings: Bool
    // Absent in legacy archives, whose manifest accumulated every claim revision.
    private let documentIndexVersion: Int?

    init(scope: FinanceSession.Scope, journal: Journal, sourceKey: SymmetricKey?) throws {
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
        let rebuilt = try journal.verifiedReplay()
        let summary = try BackupSummary(journal: rebuilt, sourceAvailable: sourceKey != nil,
                                        epoch: epoch, olderEpoch: archived < current)
        let expected: [String]
        switch documentIndexVersion {
        case nil:
            let historical = rebuilt.history.values.flatMap { $0.command.claims?.claims ?? [] }
            expected = Set(historical.flatMap(\.documents)).union(rebuilt.originalLinks.keys).sorted()
        case 2: expected = summary.missingDocuments
        default: throw FinanceError.unsupported
        }
        guard expected == missingDocuments, summary.missingMappings == missingMappings,
              status == (missingDocuments.isEmpty && !missingMappings && sourceKey != nil ? "journal_only" : "partial")
        else { throw FinanceError.corrupt }
        return summary
    }
}
