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

    func seal(_ journal: Journal, epoch: String, material: String, id: String, originals: [String: Data]? = nil) throws -> Data {
        let (key, context) = try derive(material, id: id)
        let raw = try JSONEncoder().encode(Copy(originalEpoch: epoch, journal: journal, originals: originals))
        guard raw.count <= Self.limit - 28,
              let sealed = try AES.GCM.seal(raw, using: key, authenticating: context).combined else {
            throw FinanceError.invalid
        }
        return sealed
    }

    func open(_ id: String, scope: FinanceSession.Scope, material: String, book: String? = nil) throws -> ReadOnlyRestore {
        let (key, context) = try derive(material, id: id)
        try validateDirectory()
        let url = directory.appendingPathComponent(id)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (29...Self.limit).contains(size) else { throw FinanceError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: Self.limit + 1), bytes.count == size else { throw FinanceError.corrupt }
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: context)
        let copy = try JSONDecoder().decode(Copy.self, from: clear)
        guard let epoch = Int64(copy.originalEpoch), let current = Int64(scope.epoch),
              epoch > 0, epoch <= current else { throw FinanceError.denied }
        if copy.originals != nil, copy.journal.bookID != book { throw FinanceError.denied }
        let replay = try copy.journal.verifiedReplay()
        let summary = try BackupSummary(journal: replay, sourceAvailable: false, epoch: copy.originalEpoch,
                                        olderEpoch: epoch < current, originalIDs: copy.originals?.keys.sorted())
        return try ReadOnlyRestore(id: id, summary: summary, statement: replay.summary(),
                                  originalDigests: (copy.originals ?? [:]).mapValues { Data(SHA256.hash(data: $0)) })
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
