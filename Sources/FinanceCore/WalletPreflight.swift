#if canImport(CryptoKit) && canImport(Security)
import Foundation
import CryptoKit

struct WalletPreflight: Sendable {
    struct Progress: Sendable, Codable, Equatable {
        let id: String
        let checked, total: Int
        var complete: Bool { checked == total }
    }
    struct Checkpoint: Codable, Equatable {
        let progress: Progress
        let fingerprint: Data
    }

    struct Store {
        private let file: URL
        private let key: SymmetricKey
        private let binding: Data

        init(ledger: URL, scope: FinanceSession.Scope, book: String, key: SymmetricKey) throws {
            binding = try JSONEncoder().encode(["finance_wallet_preflight_v1", scope.owner, scope.epoch, book, scope.device])
            let salt = Data(SHA256.hash(data: binding))
            self.key = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: binding, outputByteCount: 32)
            file = ledger.appendingPathExtension("preflight-" + salt.map { String(format: "%02x", $0) }.joined())
        }

        func read() throws -> Checkpoint? {
            let data: Data
            do { data = try Data(contentsOf: file) }
            catch CocoaError.fileReadNoSuchFile { return nil }
            guard data.count < 1024 else { throw FinanceError.corrupt }
            let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: binding)
            let saved = try JSONDecoder().decode(Checkpoint.self, from: raw)
            let p = saved.progress
            guard saved.fingerprint.count == 32, UUID(uuidString: p.id) != nil, (1...100_000).contains(p.total),
                  (0...p.total).contains(p.checked), p.complete || p.checked.isMultiple(of: pageSize)
            else { throw FinanceError.corrupt }
            return saved
        }

        func write(_ value: Checkpoint?, replacing previous: Checkpoint?) throws {
            guard try read() == previous else { throw FinanceError.stale }
            guard let value else {
                guard previous != nil else { throw FinanceError.stale }
                try FileManager.default.removeItem(at: file)
                return
            }
            let raw = try JSONEncoder().encode(value)
            guard let bytes = try AES.GCM.seal(raw, using: key, authenticating: binding).combined
            else { throw FinanceError.corrupt }
            try bytes.write(to: file, options: .atomic)
        }
    }

    static let pageSize = 500
    private static let header = Data((StatementCSV.Wallet.wechat.header.joined(separator: ",") + "\n").utf8)
    let selection: String
    let mapping: WalletMapping
    private let offsets: [Int]
    var checkpoint: Checkpoint

    init(selection: String, bytes: Data, mapping: WalletMapping, key: SymmetricKey, saved: Checkpoint?) throws {
        guard bytes.count <= 16 << 20, bytes.starts(with: Self.header), bytes.last == 10,
              !bytes.contains(34), !bytes.contains(13), !bytes.contains(0),
              String(data: bytes, encoding: .utf8) != nil else { throw FinanceError.unsupported }
        var positions = [Int]()
        for index in bytes.indices where bytes[index] == 10 {
            guard positions.count <= 100_000 else { throw FinanceError.overflow }
            positions.append(index + 1)
        }
        let count = positions.count - 1
        guard count > 0 else { throw FinanceError.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let material = Data(StatementCSV.Wallet.wechat.version.utf8) + Data(SHA256.hash(data: bytes))
            + (try encoder.encode(mapping))
        let fingerprint = Data(HMAC<SHA256>.authenticationCode(for: material, using: key))
        if let saved {
            guard saved.fingerprint == fingerprint, saved.progress.total == count else { throw FinanceError.stale }
        }
        self.selection = selection
        self.mapping = mapping
        offsets = positions
        let progress = Progress(id: financeID(), checked: saved?.progress.checked ?? 0, total: count)
        checkpoint = Checkpoint(progress: progress, fingerprint: fingerprint)
    }

    func next(bytes: Data, journal: Journal, key: SymmetricKey) throws -> Checkpoint {
        let p = checkpoint.progress
        guard !p.complete else { throw FinanceError.stale }
        let end = min(p.total, p.checked + Self.pageSize)
        let data = Self.header + bytes[offsets[p.checked]..<offsets[end]]
        let rows = try StatementCSV.walletPreview(data, sourceAccount: mapping.sourceAccount, channels: mapping.channels,
                                                  expense: mapping.expense, journal: journal, sourceKey: key)
        guard rows.wallet == .wechat, rows.total == end - p.checked else { throw FinanceError.corrupt }
        return Checkpoint(progress: Progress(id: p.id, checked: end, total: p.total), fingerprint: checkpoint.fingerprint)
    }
}
#endif
