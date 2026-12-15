#if canImport(CryptoKit) && canImport(Security)
import Foundation
import CryptoKit

// Deliberately separate from Journal, pending mutations, backup and sync DTOs.
struct LocalDraft: Codable, Sendable, Equatable {
    var kind, day, funding, lines, original: String

    struct Saved: Codable, Equatable, Sendable {
        let version: String
        let form: LocalDraft
    }

    enum Action: Sendable {
        case load
        case save(LocalDraft, expected: String?)
        case discard(expected: String)
    }

    func validate() throws {
        let fields = [(kind, 9), (day, 10), (funding, 128), (lines, 4096), (original, 128)]
        guard ["", "expense", "income", "transfer", "repayment", "refund"].contains(kind),
              fields.contains(where: { $0.0.unicodeScalars.contains { !$0.properties.isWhitespace } }),
              fields.allSatisfy({ field, limit in
                  field.unicodeScalars.count <= limit &&
                      field.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
              }) else { throw FinanceError.invalid }
    }

    struct Store {
        let folder: URL
        private let binding: Data
        private let key: SymmetricKey
        private var file: URL { folder.appendingPathComponent("form.sealed") }

        init(ledger: URL, scope: FinanceSession.Scope, book: String, key: SymmetricKey) throws {
            guard key.bitCount == 256 else { throw FinanceError.denied }
            binding = try JSONEncoder().encode(["finance_local_draft_v1", scope.owner, scope.epoch, book, scope.device])
            let salt = Data(SHA256.hash(data: binding))
            self.key = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: binding, outputByteCount: 32)
            folder = ledger.deletingLastPathComponent()
                .appendingPathComponent("draft-" + salt.map { String(format: "%02x", $0) }.joined())
        }

        private func load() throws -> Saved? {
            let data: Data
            do { data = try Data(contentsOf: file) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            guard data.count <= 32768 else { throw FinanceError.corrupt }
            let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: binding)
            let value = try JSONDecoder().decode(Saved.self, from: raw)
            let object = try JSONSerialization.jsonObject(with: raw) as? NSDictionary
            let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
            guard object == known, let uuid = UUID(uuidString: value.version),
                  uuid.uuidString.lowercased() == value.version, uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2
            else { throw FinanceError.corrupt }
            try value.form.validate()
            return value
        }

        // Called under the service file lock and a live grant. Never treat
        // authentication or decoding failures as a free slot.
        func apply(_ action: Action) throws -> Saved? {
            let current = try load()
            switch action {
            case .load: return current
            case let .discard(expected):
                guard current?.version == expected else { throw FinanceError.stale }
                try FileManager.default.removeItem(at: file)
                return nil
            case let .save(form, expected):
                guard current?.version == expected else { throw FinanceError.stale }
                try form.validate()
                let next = Saved(version: financeID(), form: form)
                let raw = try JSONEncoder().encode(next)
                guard let bytes = try AES.GCM.seal(raw, using: key, authenticating: binding).combined
                else { throw FinanceError.corrupt }
                var directory = folder, flags = URLResourceValues()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                flags.isExcludedFromBackup = true
                try directory.setResourceValues(flags)
                try bytes.write(to: file, options: .atomic)
                return next
            }
        }
    }
}
#endif
