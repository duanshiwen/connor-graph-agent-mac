import Foundation
import CryptoKit

// This copy has no write API, active sync queue, wallet key or session credentials.
struct ReadOnlyRestore: Sendable {
    let id: String
    let summary: BackupSummary
    let statement: Statement
    let originalDigests: [String: Data]
}

struct RestoreStore {
    private struct Copy: Codable {
        let originalEpoch: String
        let journal: Journal
        let originals: [String: Data]?
        let frozen: FrozenEntityEvidence?
        let archiveDigest: Data?
    }

    private let directory: URL
    private let binding: Data
    private let fm = FileManager.default
    // Local JSON stores the authenticated original bytes as base64. The
    // portable container itself remains capped at 16 MiB.
    private static let limit = 24 * 1024 * 1024 + 28

    init(local: URL, binding: Data) {
        directory = local.appendingPathExtension("readonly")
        self.binding = binding
    }

    private func validateDirectory() throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw FinanceError.denied }
    }

    private func valid(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    func ids() throws -> [String] {
        guard fm.fileExists(atPath: directory.path) else { return [] }
        try validateDirectory()
        return try fm.contentsOfDirectory(atPath: directory.path).filter(valid).sorted()
    }

    private func derive(_ material: String, id: String) throws -> (SymmetricKey, Data) {
        guard valid(id), material.utf8.count == 44, let data = Data(base64Encoded: material),
              data.count == 32, data.base64EncodedString() == material else { throw FinanceError.invalid }
        let context = Data("connor.apple.readonly.v1/".utf8) + binding + Data(id.utf8)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: data), salt: Data(id.utf8),
                                          info: context, outputByteCount: 32)
        return (key, context)
    }

    func seal(_ journal: Journal, epoch: String, material: String, id: String, originals: [String: Data]? = nil, frozen: FrozenEntityEvidence? = nil, archiveDigest: Data? = nil) throws -> Data {
        let (key, context) = try derive(material, id: id)
        try journal.verifyFillDocuments(originals ?? [:])
        let raw = try JSONEncoder().encode(Copy(originalEpoch: epoch, journal: journal, originals: originals, frozen: frozen, archiveDigest: archiveDigest))
        guard raw.count <= Self.limit - 28,
              let sealed = try AES.GCM.seal(raw, using: key, authenticating: context).combined else {
            throw FinanceError.invalid
        }
        return sealed
    }

    func open(_ id: String, scope: FinanceSession.Scope, material: String, book: String? = nil) throws -> ReadOnlyRestore {
        let (copy, summary) = try verified(id, bytes: bytes(id), scope: scope, material: material, book: book)
        return try ReadOnlyRestore(id: id, summary: summary, statement: copy.journal.summary(),
                                  originalDigests: (copy.originals ?? [:]).mapValues { Data(SHA256.hash(data: $0)) })
    }

    private func bytes(_ id: String) throws -> Data {
        guard valid(id) else { throw FinanceError.invalid }
        try validateDirectory()
        let url = directory.appendingPathComponent(id)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (29...Self.limit).contains(size) else { throw FinanceError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: Self.limit + 1), bytes.count == size else { throw FinanceError.corrupt }
        return bytes
    }

    private func verified(_ id: String, bytes: Data, scope: FinanceSession.Scope, material: String,
                          book: String?) throws -> (Copy, BackupSummary) {
        let (key, context) = try derive(material, id: id)
        var clear = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: context)
        defer { clear.resetBytes(in: clear.indices) }
        let copy = try JSONDecoder().decode(Copy.self, from: clear)
        guard let epoch = Int64(copy.originalEpoch), let current = Int64(scope.epoch),
              epoch > 0, epoch <= current else { throw FinanceError.denied }
        if copy.originals != nil, copy.journal.bookID != book { throw FinanceError.denied }
        try copy.journal.verifyFillDocuments(copy.originals ?? [:])
        let replay = try copy.journal.verifiedReplay()
        var summary = try BackupSummary(journal: replay, sourceAvailable: false, epoch: copy.originalEpoch,
                                        olderEpoch: epoch < current, originalIDs: copy.originals?.keys.sorted())
        try copy.frozen?.verify(replay.bookID, owner: scope.owner, epoch: copy.originalEpoch)
        #if FINANCE_ISOLATED_TESTS
        try copy.frozen?.audit?.verify(replay)
        #endif
        summary.include(copy.frozen)
        return (Copy(originalEpoch: copy.originalEpoch, journal: replay, originals: copy.originals, frozen: copy.frozen, archiveDigest: copy.archiveDigest), summary)
    }

    func selection(_ id: String, material: String, scope: FinanceSession.Scope,
                   book: String) throws -> (ReadOnlyRestore, Data) {
        let snapshot = try bytes(id)
        let (copy, summary) = try verified(id, bytes: snapshot, scope: scope, material: material, book: book)
        guard copy.journal.bookID == book, copy.originalEpoch == scope.epoch else { throw FinanceError.denied }
        let opened = try ReadOnlyRestore(id: id, summary: summary, statement: copy.journal.summary(),
            originalDigests: (copy.originals ?? [:]).mapValues { Data(SHA256.hash(data: $0)) })
        return (opened, Data(SHA256.hash(data: snapshot)))
    }

    #if FINANCE_ISOLATED_TESTS
    func assemble(_ id:String, original:Data, scope:FinanceSession.Scope, book:String, material:String) throws -> Data {
        let snapshot = try bytes(id)
        let (target, summary) = try verified(id,bytes:snapshot,scope:scope,material:material,book:book)
        guard target.originalEpoch == scope.epoch, target.journal.bookID == book,
              target.archiveDigest == Data(SHA256.hash(data:original)),
              summary.missingDocuments.isEmpty, summary.historicalMissing.isEmpty,
              let documents = target.originals else { throw FinanceError.denied }
        let body = try BackupContainer.open(original,material:material)
        let inner: Data
        if body.starts(with:OriginalBundle.magic) {
            inner = try OriginalBundle.decode(body).archive
        } else { inner = original }
        let packed = try OriginalBundle.encode(archive:inner,ids:documents.keys.sorted()) { key in
            guard let value = documents[key] else { throw FinanceError.corrupt }
            return value
        }
        return try BackupContainer.seal(packed,material:material)
    }
    #endif

    func verifyInputs(_ inputs: [String: Data]) throws {
        for (id, digest) in inputs {
            guard try Data(SHA256.hash(data: bytes(id))) == digest else { throw FinanceError.stale }
        }
    }

    func supplement(target: String, material: String, donor: String, donorMaterial: String,
                    scope: FinanceSession.Scope, book: String, id: String) throws
        -> (sealed: Data, preview: BackupSummary, inputs: [String: Data]) {
        guard target != donor else { throw FinanceError.invalid }
        let a = try bytes(target), b = try bytes(donor)
        let (base, summary) = try verified(target, bytes: a, scope: scope, material: material, book: book)
        let (source, _) = try verified(donor, bytes: b, scope: scope, material: donorMaterial, book: book)
        guard base.journal.bookID == book, source.journal.bookID == book,
              base.originalEpoch == scope.epoch, source.originalEpoch == scope.epoch else { throw FinanceError.denied }
        var documents = base.originals ?? [:]
        let needed = Set(summary.missingDocuments + summary.historicalMissing)
        for (key, data) in source.originals ?? [:] {
            if let existing = documents[key], existing != data { throw FinanceError.corrupt }
            if needed.contains(key) { documents[key] = data }
        }
        guard documents.count > (base.originals?.count ?? 0), documents.count <= 4096 else { throw FinanceError.invalid }
        let sealed = try seal(base.journal, epoch: scope.epoch, material: material, id: id, originals: documents, frozen: base.frozen, archiveDigest: base.archiveDigest)
        let (_, preview) = try verified(id, bytes: sealed, scope: scope, material: material, book: book)
        return (sealed, preview, [target: Data(SHA256.hash(data: a)), donor: Data(SHA256.hash(data: b))])
    }

    func commit(id: String, sealed: Data, capacity: Int = .max, publish: (() throws -> Void) throws -> Void) throws {
        guard valid(id) else { throw FinanceError.invalid }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try validateDirectory()
        guard let available = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              min(capacity, available) >= sealed.count else { throw CocoaError(.fileWriteOutOfSpace) }
        let staging = directory.appendingPathComponent(".pending-" + financeID())
        defer { try? fm.removeItem(at: staging) }
        try sealed.write(to: staging, options: .withoutOverwriting)
        // An exclusive hard link publishes only a complete file and never replaces an existing copy.
        try publish { try fm.linkItem(at: staging, to: directory.appendingPathComponent(id)) }
    }
}
