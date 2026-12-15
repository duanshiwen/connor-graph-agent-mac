#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit
import Darwin

// Test-only subset, deliberately unrelated to read-only backup and portable restore formats.
actor TestMigration {
    struct Summary: Equatable, Sendable {
        let schema: String
        let revision, postings: Int
        let currency: Currency
        let statement: Statement
    }
    struct Export: Sendable {
        let archive: Data
        let material: String
        let summary: Summary
    }
    final class Ticket: Sendable {
        let summary: Summary
        fileprivate let expires: ContinuousClock.Instant
        fileprivate init(summary: Summary, expires: ContinuousClock.Instant) {
            self.summary = summary
            self.expires = expires
        }
    }
    private struct Envelope: Codable {
        let owner, epoch: String
        let sourceKeyDigest: Data
        let journal: Journal
    }
    private static let marker = Data("test-only.apple.manual-migration.v1\n".utf8)
    private let session: FinanceSession
    private let book: String
    private let key: SymmetricKey
    private let now: @Sendable () -> ContinuousClock.Instant
    nonisolated let directory: URL
    private var pending: (ticket: Ticket, sealed: Data)?
    private var committed = false

    init(session: FinanceSession, book: String, targetKey: SymmetricKey, syncEnabled: Bool,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws {
        try session.authorized(writing: true) {}
        guard !syncEnabled, targetKey.bitCount == 256 else { throw FinanceError.denied }
        self.session = session
        self.book = book
        self.key = targetKey
        self.now = now
        // No destination path from the caller or archive can select a live ledger.
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("migration-" + financeID(), isDirectory: true)
    }

    private static func digest(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data(SHA256.hash(data: Data($0))) }
    }

    private static func validate(_ journal: Journal) throws -> Summary {
        guard !journal.history.isEmpty, journal.pendingSeal.isEmpty, journal.initialAccounts != nil else { throw FinanceError.denied }
        for operation in journal.history.values {
            let command = operation.command
            guard operation.sequence != nil, !command.changes.isEmpty,
                  command == Mutation(requestID: command.requestID, bookID: journal.bookID,
                                      currency: journal.ledger.currency, changes: command.changes),
                  command.changes.allSatisfy({ $0.replacement?.strong_key == nil }) else { throw FinanceError.denied }
        }
        let verified = try journal.verifiedReplay()
        return try Summary(schema: verified.schemaVersion, revision: verified.history.count,
                           postings: verified.ledger.transactions.count, currency: verified.ledger.currency,
                           statement: verified.summary())
    }

    static func export(_ journal: Journal, scope: FinanceSession.Scope, key: SymmetricKey,
                       access: FinanceService.MigrationAccess) throws -> Export {
        let summary = try validate(journal)
        let recovery = SymmetricKey(size: .bits256)
        let payload = Envelope(owner: scope.owner, epoch: scope.epoch, sourceKeyDigest: digest(key), journal: journal)
        let box = try AES.GCM.seal(JSONEncoder().encode(payload), using: recovery, authenticating: marker)
        guard let body = box.combined else { throw FinanceError.corrupt }
        return Export(archive: marker + body, material: recovery.withUnsafeBytes { Data($0).base64EncodedString() },
                      summary: summary)
    }

    func preview(_ archive: Data, material: String) throws -> Ticket {
        pending = nil
        try session.authorized(writing: true) {}
        guard !committed, !FileManager.default.fileExists(atPath: directory.path), archive.starts(with: Self.marker),
              let bytes = Data(base64Encoded: material), bytes.count == 32, bytes.base64EncodedString() == material,
              SymmetricKey(data: bytes) != key else { throw FinanceError.denied }
        let box = try AES.GCM.SealedBox(combined: archive.dropFirst(Self.marker.count))
        let raw = try AES.GCM.open(box, using: SymmetricKey(data: bytes), authenticating: Self.marker)
        let payload = try JSONDecoder().decode(Envelope.self, from: raw)
        guard payload.owner == session.scope.owner, payload.epoch == session.scope.epoch,
              payload.journal.bookID == book, payload.sourceKeyDigest != Self.digest(key) else { throw FinanceError.denied }
        let summary = try Self.validate(payload.journal)
        let local = try AES.GCM.seal(JSONEncoder().encode(payload.journal), using: key, authenticating: session.storageBinding)
        guard let sealed = local.combined else { throw FinanceError.corrupt }
        return try session.authorized(writing: true) {
            let ticket = Ticket(summary: summary, expires: now().advanced(by: .seconds(300)))
            pending = (ticket, sealed)
            return ticket
        }
    }

    func cancel() { pending = nil }

    private func verify(_ file: URL) throws -> Journal {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let journal = try JSONDecoder().decode(Journal.self, from: raw)
        guard journal.bookID == book else { throw FinanceError.denied }
        return try journal.verifiedReplay()
    }

    func confirmFromNativeView(_ ticket: Ticket, beforePublish: @Sendable () throws -> Void = {}) throws {
        guard let draft = pending, draft.ticket === ticket else { throw FinanceError.stale }
        pending = nil
        try session.authorized(writing: true) {}
        let fm = FileManager.default
        guard now() < ticket.expires, !fm.fileExists(atPath: directory.path) else { throw FinanceError.stale }
        let shadow = directory.deletingLastPathComponent().appendingPathComponent("shadow-" + financeID(), isDirectory: true)
        try fm.createDirectory(at: shadow, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer { if !published { try? fm.removeItem(at: shadow) } }
        let staged = shadow.appendingPathComponent("journal")
        try draft.sealed.write(to: staged, options: .withoutOverwriting)
        guard try Self.validate(verify(staged)) == ticket.summary else { throw FinanceError.corrupt }
        try beforePublish()
        try session.authorized(writing: true) {
            guard !Task.isCancelled, now() < ticket.expires,
                  renamex_np(shadow.path, directory.path, UInt32(RENAME_EXCL)) == 0 else { throw FinanceError.stale }
            published = true
            committed = true
        }
    }

    func reopen() throws -> FinanceService {
        guard committed else { throw FinanceError.denied }
        try session.authorized(writing: true) {}
        let file = directory.appendingPathComponent("journal")
        let journal = try verify(file)
        return try session.authorized(writing: true) {
            FinanceService(isolated: journal, file: file, session: session, testKey: key)
        }
    }
}
#endif
