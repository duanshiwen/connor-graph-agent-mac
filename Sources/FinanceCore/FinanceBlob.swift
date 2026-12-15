import Foundation
import CryptoKit

// Only ciphertext leaves this type. The local metadata box is not a wire
// format and must not be submitted to ordinary sync or the posting stream.
enum FinanceBlob {
    static let chunkSize = 256 * 1024
    static let maxParts = 65_536

    struct Scope: Sendable {
        let owner, epoch, version: String
        init(owner: String, epoch: String, version: String) throws {
            for text in [owner, epoch, version] {
                guard let value = Int64(text), value > 0, String(value) == text else { throw FinanceError.invalid }
            }
            self.owner = owner
            self.epoch = epoch
            self.version = version
        }

        fileprivate func aad(_ blob: String, index: String? = nil) throws -> Data {
            if let index {
                return try JSONEncoder().encode(["finance_blob_v1", owner, epoch, blob, index])
            }
            return try JSONEncoder().encode(["finance_blob_local_v1", owner, epoch, blob, version])
        }
    }

    struct Part: Codable, Equatable, Sendable {
        let index: String
        let envelope: FinanceRecord.Envelope
    }

    struct Package: Sendable {
        let blobId: String
        let sealedMetadata: Data
        let parts: [Part]
    }

    private struct Metadata: Codable, Sendable {
        let fileKey: Data
        let manifest: Manifest
    }

    private struct Manifest: Codable, Sendable {
        struct Entry: Codable, Sendable {
            let index, length, sha256: String
        }
        let blobId, length, sha256: String
        let parts: [Entry]

        func validate() throws {
            guard let id = UUID(uuidString: blobId), id.uuidString.lowercased() == blobId,
                  id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2,
                  (1...maxParts).contains(parts.count), validHash(sha256) else { throw FinanceError.invalid }
            var size = 0
            for (index, item) in parts.enumerated() {
                guard item.index == String(index), let n = Int(item.length), String(n) == item.length,
                      (1...chunkSize).contains(n), validHash(item.sha256) else { throw FinanceError.invalid }
                size += n
            }
            guard String(size) == length else { throw FinanceError.corrupt }
        }

        private func validHash(_ text: String) -> Bool {
            text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func seal(_ bytes: Data, scope: Scope, contentKey: SymmetricKey, size: Int = chunkSize) throws -> Package {
        guard contentKey.bitCount == 256, (1...chunkSize).contains(size),
              !bytes.isEmpty, bytes.count <= maxParts * size else { throw FinanceError.invalid }
        let id = financeID()
        let fileKey = SymmetricKey(size: .bits256)
        var parts = [Part](), entries = [Manifest.Entry](), seen = Set<String>()
        for offset in stride(from: bytes.startIndex, to: bytes.endIndex, by: size) {
            let index = String(parts.count)
            let chunk = bytes[offset..<min(offset + size, bytes.endIndex)]
            let box = try AES.GCM.seal(chunk, using: fileKey, authenticating: scope.aad(id, index: index))
            let nonce = Data(box.nonce).base64EncodedString()
            guard seen.insert(nonce).inserted else { throw FinanceError.corrupt }
            parts.append(Part(index: index, envelope: .init(alg: "A256GCM", keyVersion: scope.version, nonce: nonce,
                                                            ciphertext: (box.ciphertext + box.tag).base64EncodedString())))
            entries.append(.init(index: index, length: String(chunk.count), sha256: digest(chunk)))
        }
        let manifest = Manifest(blobId: id, length: String(bytes.count), sha256: digest(bytes), parts: entries)
        let metadata = Metadata(fileKey: fileKey.withUnsafeBytes { Data($0) }, manifest: manifest)
        let box = try AES.GCM.seal(JSONEncoder().encode(metadata), using: contentKey, authenticating: scope.aad(id))
        guard let encrypted = box.combined else { throw FinanceError.corrupt }
        return Package(blobId: id, sealedMetadata: encrypted, parts: parts)
    }

    struct Receiver: Sendable {
        private let manifest: Manifest
        private let key: SymmetricKey
        private let scope: Scope
        private var verified = [Int: Part]()
        private var nonces = Set<String>()

        init(blobId: String, sealedMetadata: Data, scope: Scope, contentKey: SymmetricKey) throws {
            guard contentKey.bitCount == 256, sealedMetadata.count <= 16 << 20 else { throw FinanceError.invalid }
            let box = try AES.GCM.SealedBox(combined: sealedMetadata)
            let raw = try AES.GCM.open(box, using: contentKey, authenticating: scope.aad(blobId))
            try self.init(raw: raw, scope: scope)
            guard manifest.blobId == blobId else { throw FinanceError.corrupt }
        }

        #if FINANCE_ISOLATED_TESTS
        init(synthetic: Data, scope: Scope) throws { try self.init(raw: synthetic, scope: scope) }
        #endif

        private init(raw: Data, scope: Scope) throws {
            let decoded = try JSONDecoder().decode(Metadata.self, from: raw)
            guard decoded.fileKey.count == 32 else { throw FinanceError.invalid }
            try decoded.manifest.validate()
            manifest = decoded.manifest
            key = SymmetricKey(data: decoded.fileKey)
            self.scope = scope
        }

        var missing: [Int] { manifest.parts.indices.filter { verified[$0] == nil } }

        private func open(_ part: Part, at index: Int) throws -> Data {
            let entry = manifest.parts[index], e = part.envelope
            guard e.alg == "A256GCM", e.keyVersion == scope.version, e.nonce.utf8.count == 16,
                  e.ciphertext.utf8.count <= 1 << 20,
                  let nonce = Data(base64Encoded: e.nonce), nonce.count == 12, nonce.base64EncodedString() == e.nonce,
                  let bytes = Data(base64Encoded: e.ciphertext), bytes.base64EncodedString() == e.ciphertext,
                  String(bytes.count - 16) == entry.length else { throw FinanceError.corrupt }
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                             ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
            let raw = try AES.GCM.open(box, using: key, authenticating: scope.aad(manifest.blobId, index: entry.index))
            guard digest(raw) == entry.sha256 else { throw FinanceError.corrupt }
            return raw
        }

        // A failed download never displaces a verified part. Retry the
        // original ciphertext at the same index, in any arrival order.
        mutating func receive(_ part: Part) throws {
            guard let index = Int(part.index), String(index) == part.index, manifest.parts.indices.contains(index)
            else { throw FinanceError.invalid }
            if let previous = verified[index] {
                guard previous == part else { throw FinanceError.corrupt }
                return
            }
            _ = try open(part, at: index)
            guard nonces.insert(part.envelope.nonce).inserted else { throw FinanceError.corrupt }
            verified[index] = part
        }

        func read() throws -> Data {
            guard verified.count == manifest.parts.count else { throw FinanceError.stale }
            var result = Data()
            for i in manifest.parts.indices {
                guard let part = verified[i] else { throw FinanceError.stale }
                result.append(try open(part, at: i))
            }
            guard String(result.count) == manifest.length, digest(result) == manifest.sha256 else {
                throw FinanceError.corrupt
            }
            return result
        }
    }
}
