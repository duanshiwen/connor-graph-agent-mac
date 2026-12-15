import CryptoKit
import Foundation

/// CNFK0001 is an isolated verification context. Keys never leave this scope
/// for a device key store, active book, sync queue, or an agent.
struct RecoveryKeyring: CustomDebugStringConvertible, CustomStringConvertible {
    var description: String { "RecoveryKeyring(redacted)" }
    var debugDescription: String { description }
    let ledger: PostingArchive
    let originals: [String: String]
    private let owner, epoch, book: String
    private let archiveKey, sourceKey: SymmetricKey
    private let contentKeys: [SymmetricKey]
    private(set) var verified = [String: ChunkArchive.Summary]()
    var missing: [String] { originals.keys.filter { verified[$0] == nil }.sorted() }
    var version: Int { contentKeys.count }

    private static func encoded(_ key: SymmetricKey) -> String {
        key.withUnsafeBytes { buffer in
            var bytes = Data(buffer)
            defer { bytes.resetBytes(in: bytes.indices) }
            return bytes.base64EncodedString()
        }
    }

    private static func prefix(_ owner: String, _ epoch: String, _ book: String, _ archive: Data) throws -> Data {
        guard (69...BackupContainer.maximumFileBytes).contains(archive.count) else { throw FinanceError.invalid }
        let hash = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        return Data("CNFK0001\n\(owner)\n\(epoch)\n\(book)\n\(hash)\n".utf8)
    }

    static func seal(owner: String, epoch: String, book: String, archive: Data, originals: [String: String],
                     archiveKey: SymmetricKey, sourceKey: SymmetricKey,
                     contentKeys: [SymmetricKey]) throws -> (sealed: Data, material: String) {
        guard (1...4096).contains(contentKeys.count), originals.count <= 4096 else { throw FinanceError.invalid }
        var payload = try prefix(owner, epoch, book, archive)
        defer { payload.resetBytes(in: payload.indices) }
        payload.append(contentsOf: "\(contentKeys.count)\n".utf8)
        for (id, hash) in originals.sorted(by: { $0.key < $1.key }) {
            guard id.utf8.count == 36, hash.utf8.count == 64 else { throw FinanceError.invalid }
            payload.append(contentsOf: "\(id)=\(hash)\n".utf8)
        }
        payload.append(10)
        payload.reserveCapacity(payload.count + 32 * (2 + contentKeys.count))
        for key in [archiveKey, sourceKey] + contentKeys {
            guard key.bitCount == 256 else { throw FinanceError.invalid }
            key.withUnsafeBytes { payload.append(contentsOf: $0) }
        }
        let material = BackupContainer.newRecoveryMaterial()
        let sealed = try BackupContainer.seal(payload, material: material)
        _ = try open(sealed, material: material, owner: owner, epoch: epoch, book: book, archive: archive)
        return (sealed, material)
    }

    static func open(_ sealed: Data, material: String, owner: String, epoch: String, book: String,
                     archive: Data) throws -> Self {
        guard sealed.count <= 551_000 else { throw FinanceError.invalid }
        var payload = try BackupContainer.open(sealed, material: material)
        defer { payload.resetBytes(in: payload.indices) }
        let start = try prefix(owner, epoch, book, archive)
        guard payload.starts(with: start) else { throw FinanceError.denied }
        var offset = start.count
        func line(_ maximum: Int) throws -> String {
            guard let end = payload[offset...].prefix(maximum + 1).firstIndex(of: 10),
                  let text = String(data: payload[offset..<end], encoding: .ascii) else { throw FinanceError.invalid }
            offset = end + 1
            return text
        }
        let raw = try line(4)
        guard let count = Int(raw), (1...4096).contains(count), String(count) == raw else { throw FinanceError.invalid }
        var last = "", originals = [String: String]()
        while true {
            let row = try line(101)
            if row.isEmpty { break }
            let pair = row.split(separator: "=", omittingEmptySubsequences: false)
            guard originals.count < 4096, pair.count == 2, pair[1].utf8.count == 64,
                  pair[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw FinanceError.invalid }
            let id = String(pair[0])
            guard id > last else { throw FinanceError.invalid }
            _ = try ChunkArchive(owner: owner, epoch: epoch, book: book, document: id)
            originals[id] = String(pair[1])
            last = id
        }
        guard payload.count - offset == 32 * (count + 2), var recovery = Data(base64Encoded: material)
        else { throw FinanceError.invalid }
        defer { recovery.resetBytes(in: recovery.indices) }
        // Keep only fingerprints for uniqueness checks.
        var seen = Set([SHA256.hash(data: Data(repeating: 0, count: 32))])
        guard seen.insert(SHA256.hash(data: recovery)).inserted else { throw FinanceError.invalid }
        func key() throws -> SymmetricKey {
            let bytes = payload[offset..<(offset + 32)]
            guard seen.insert(SHA256.hash(data: bytes)).inserted else { throw FinanceError.invalid }
            offset += 32
            return SymmetricKey(data: bytes)
        }
        let archiveKey = try key(), sourceKey = try key()
        let keys = try (0..<count).map { _ in try key() }
        let ledger = try PostingArchive.open(archive, material: encoded(archiveKey), owner: owner, epoch: epoch,
                                             book: book, catalog: true, matched: true, versioned: true)
        return Self(ledger: ledger, originals: originals, owner: owner, epoch: epoch, book: book,
                    archiveKey: archiveKey, sourceKey: sourceKey, contentKeys: keys)
    }

    #if FINANCE_ISOLATED_TESTS
    func offlineRepair(session: FinanceSession, document: String, directory: URL,
                       manifest: Data? = nil) throws -> ChunkArchive.OfflineRepair {
        guard let expected = originals[document] else { throw FinanceError.denied }
        return try .init(session: session, owner: owner, epoch: epoch, book: book, document: document,
                         expected: expected, material: Self.encoded(archiveKey), directory: directory, manifest: manifest)
    }
    #endif

    mutating func verifyParts(session: FinanceSession, directory: URL, document: String,
                              stage: FileHandle? = nil, check: () throws -> Void) throws -> [Int] {
        guard let expected = originals[document] else { throw FinanceError.denied }
        let reader = try ChunkArchive.OfflineRepair(session: session, owner: owner, epoch: epoch, book: book,
            document: document, expected: expected, material: Self.encoded(archiveKey), directory: directory, readOnly: true)
        let status = try reader.inspect(stage: stage, validate: check)
        verified[document] = status.verified
        return status.missing
    }

    mutating func verify(_ file: FileHandle, document: String, stage: FileHandle? = nil,
                         check: () throws -> Void = {}) throws {
        guard let expected = originals[document] else { throw FinanceError.invalid }
        let reader = try ChunkArchive(owner: owner, epoch: epoch, book: book, document: document)
        verified[document] = try reader.verify(file, material: Self.encoded(archiveKey), expectedCiphertext: expected,
                                               stage: stage, check: check)
    }
}
