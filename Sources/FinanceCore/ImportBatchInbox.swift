#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

struct ImportBatchInbox: Codable {
    struct Codec {
        private let aad: Data
        private let key: SymmetricKey

        init(scope: FinanceSession.Scope, seed: Journal, key: SymmetricKey) throws {
            guard key.bitCount == 256, seed.pendingSeal.isEmpty, seed.ledger.currency == .CNY else { throw FinanceError.denied }
            aad = try JSONEncoder().encode(["finance_import_batches_v1", scope.owner, scope.epoch, seed.bookID])
            self.key = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(SHA256.hash(data: aad)),
                                              info: aad, outputByteCount: 32)
        }

        func open(_ encrypted: Data?, seed: Journal) throws -> ImportBatchInbox {
            guard let encrypted else {
                // Stage only the remote subset. Local history is considered
                // independently at native preview, never copied or replaced.
                var chart = Journal(currency: seed.ledger.currency, timezone: seed.ledger.timezone,
                                    accounts: seed.ledger.accounts, liquid: seed.liquid, bookID: seed.bookID)
                chart.unknown = seed.unknown
                chart.openingDates = seed.openingDates
                chart.archived = seed.archived
                return try ImportBatchInbox(projection: ImportBatchProjection(seed: chart))
            }
            var plain = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: key, authenticating: aad)
            defer { plain.resetBytes(in: plain.indices) }
            let result = try JSONDecoder().decode(ImportBatchInbox.self, from: plain)
            let stored = result.projection.journal
            guard stored.bookID == seed.bookID, stored.ledger.currency == seed.ledger.currency,
                  stored.ledger.timezone == seed.ledger.timezone, stored.ledger.accounts == seed.ledger.accounts,
                  stored.liquid == seed.liquid, stored.unknown == seed.unknown, stored.archived == seed.archived,
                  stored.openingDates == seed.openingDates, stored.pendingSeal.isEmpty else { throw FinanceError.stale }
            return result
        }

        func seal(_ state: ImportBatchInbox) throws -> Data {
            var plain = try JSONEncoder().encode(state)
            defer { plain.resetBytes(in: plain.indices) }
            guard let bytes = try AES.GCM.seal(plain, using: key, authenticating: aad).combined
            else { throw FinanceError.corrupt }
            return bytes
        }
    }

    private(set) var projection: ImportBatchProjection
    private var accepted = [Int64: String]()
    private var waiting = [String: Set<Int64>]()

    mutating func accept(_ event: ImportBatchEvent, cursor: Int64, inbox: inout FinanceInbox) throws -> ImportBatchProjection.Status {
        let batch = event.header.batch
        // The original unsealed vector is a parser fixture only. Every
        // received commit must refer to the actual envelope identifiers.
        if case .commit(_, nil) = event.payload { throw FinanceError.invalid }
        if let previous = accepted[cursor] {
            guard previous == batch, let status = projection.status(batch) else { throw FinanceError.corrupt }
            return status
        }
        guard inbox.states[cursor]?.complete == false else { throw FinanceError.stale }
        guard let record = inbox.items[cursor]?.record else { throw FinanceError.corrupt }
        let result = try projection.consume(event, recordID: record.recordId)
        accepted[cursor] = batch
        switch event.payload {
        case .part: try inbox.mark(cursor, as: result == .cancelled ? .applied : .stagedBlock)
        case .commit:
            waiting[batch, default: []].insert(cursor)
            try inbox.mark(cursor, as: .missingDependencies)
        case .cancel: try inbox.mark(cursor, as: .applied)
        }
        if result == .committed {
            for position in waiting.removeValue(forKey: batch) ?? [] {
                try inbox.mark(position, as: .applied)
            }
        }
        return result
    }
}
#endif
