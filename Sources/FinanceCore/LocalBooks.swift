#if canImport(CryptoKit) && canImport(Security)
import Darwin
import Foundation
import CryptoKit

// Native workspace only. One foreground authorization owns the catalogue and
// a succession of single-use book sessions. There is no sync credential here.
actor LocalBooks {
    struct Profile: Codable, Equatable, Sendable {
        var id: String = financeID()
        var name, zone: String
        var currency: Currency
        var first: AccountProfile

        func seed() throws -> Journal {
            guard LocalBooks.validID(id), id != first.id,
                  (1...80).contains(name.unicodeScalars.count),
                  name.unicodeScalars.contains(where: { !$0.properties.isWhitespace }),
                  name.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
                  TimeZone.knownTimeZoneIdentifiers.contains(zone) else { throw FinanceError.invalid }
            var journal = Journal(currency: currency, timezone: zone,
                                  accounts: ["opening": .equity, "food": .expense, "salary": .income],
                                  liquid: [], bookID: id)
            let account = AccountRevision(profile: first, archived: false, parent: nil, revision: 0)
            let command = try journal.accountMutation(account, request: financeID())
            _ = try journal.apply(command, sync: false)
            return journal
        }
    }

    struct Preview: Sendable {
        let profile: Profile
        let expires: ContinuousClock.Instant
        fileprivate let token = financeID()
    }

    struct Opening {
        let session: FinanceSession
        let file: URL
        let binding: Data
        let key: SymmetricKey
        let journal: Journal
        let fd: Int32
        fileprivate let verified: Bool
    }

    private static func validID(_ id: String) -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        return uuid.uuidString.lowercased() == id && uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
    }

    static func namespace(_ session: FinanceSession) throws -> String {
        let s = session.scope
        let context = try JSONEncoder().encode(["local-books-v1", s.owner, s.epoch, s.device])
        return SHA256.hash(data: context).map { String(format: "%02x", $0) }.joined()
    }

    private let root: URL
    private let context: Data
    private let session: FinanceSession
    private var credential: SymmetricKey?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var pending: Preview?
    private var active: FinanceService?
    private var switching = false

    init(_ protection: FinanceService.BookProtection) throws {
        try self.init(protected: protection.session, root: protection.root, credential: protection.credential)
    }

    #if FINANCE_ISOLATED_TESTS
    init(session: FinanceSession, root: URL, credential: SymmetricKey,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws {
        try self.init(protected: session, root: root, credential: credential, now: now)
    }
    #endif

    deinit { active?.session.revoke() }

    private init(protected session: FinanceSession, root: URL, credential: SymmetricKey,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws {
        guard credential.bitCount == 256, root.isFileURL else { throw FinanceError.denied }
        self.session = session
        self.credential = credential
        self.now = now
        self.root = root
        self.context = Data(try Self.namespace(session).utf8)
        try session.authorized {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var folder = root, flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try folder.setResourceValues(flags)
        }
    }

    private func material(_ label: String) throws -> (Data, SymmetricKey) {
        guard let credential else { throw FinanceError.locked }
        let aad = context + Data(label.utf8)
        return (aad, HKDF<SHA256>.deriveKey(inputKeyMaterial: credential, salt: context, info: aad, outputByteCount: 32))
    }

    private func seal<T: Encodable>(_ value: T, to url: URL, label: String) throws {
        let (aad, key) = try material(label)
        let encoded = try JSONEncoder().encode(value)
        guard let blob = try AES.GCM.seal(encoded, using: key, authenticating: aad).combined else { throw FinanceError.corrupt }
        try blob.write(to: url, options: .withoutOverwriting)
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL, label: String) throws -> T {
        let (aad, key) = try material(label)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
        return try JSONDecoder().decode(type, from: AES.GCM.open(box, using: key, authenticating: aad))
    }

    private func profile(_ id: String, in folder: URL) throws -> Profile {
        let value = try read(Profile.self, from: folder.appendingPathComponent("metadata"), label: "profile/" + id)
        guard value.id == id else { throw FinanceError.corrupt }
        _ = try value.seed()
        return value
    }

    private func journal(_ value: Profile, in folder: URL) throws -> Journal {
        let result = try read(Journal.self, from: folder.appendingPathComponent("ledger"),
                              label: value.id + "/" + value.currency.rawValue).verifiedReplay()
        guard result.bookID == value.id, result.ledger.currency == value.currency, result.ledger.timezone == value.zone,
              result.history.values.contains(where: { $0.command.account?.revision == 0 &&
                                                     $0.command.account?.profile == value.first })
        else { throw FinanceError.corrupt }
        return result
    }

    func list() throws -> [Profile] {
        try session.authorized {}
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let profiles = try folders.filter { Self.validID($0.lastPathComponent) }
            .map { try profile($0.lastPathComponent, in: $0) }.sorted { $0.id < $1.id }
        return try session.authorized { profiles }
    }

    func preview(_ profile: Profile) throws -> Preview {
        pending = nil
        guard !switching else { throw FinanceError.stale }
        try session.authorized(writing: true) {}
        _ = try profile.seed()
        guard try !list().contains(where: { $0.id == profile.id }) else { throw FinanceError.duplicate }
        return try session.authorized(writing: true) {
            let result = Preview(profile: profile, expires: now().advanced(by: .seconds(300)))
            pending = result
            return result
        }
    }

    func cancel() { pending = nil }

    func confirm(_ preview: Preview, localLossAndBackupAcknowledged: Bool) throws {
        guard let draft = pending, draft.token == preview.token else { throw FinanceError.stale }
        pending = nil
        try session.authorized(writing: true) {}
        guard !switching, localLossAndBackupAcknowledged, now() < draft.expires else { throw FinanceError.denied }
        let value = draft.profile, fm = FileManager.default
        let target = root.appendingPathComponent(value.id)
        let stage = root.appendingPathComponent(".stage-" + financeID())
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer { if !published { try? fm.removeItem(at: stage) } }
        try seal(value, to: stage.appendingPathComponent("metadata"), label: "profile/" + value.id)
        try seal(value.seed(), to: stage.appendingPathComponent("ledger"), label: value.id + "/" + value.currency.rawValue)
        _ = try journal(profile(value.id, in: stage), in: stage)
        try session.authorized(writing: true) {
            guard now() < draft.expires, !Task.isCancelled else { throw FinanceError.stale }
            guard renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw FinanceError.stale }
            published = true
        }
    }

    private func retire() async {
        pending = nil
        let previous = active
        active = nil
        previous?.session.revoke()
        await previous?.lock()
    }

    func close() async {
        session.revoke()
        credential = nil
        await retire()
    }

    func select(_ id: String) async throws -> FinanceService {
        guard !switching, Self.validID(id) else { throw FinanceError.invalid }
        switching = true
        defer { switching = false }
        await retire()
        let child = try session.bookSession()
        let folder = root.appendingPathComponent(id)
        let value = try profile(id, in: folder)
        let (aad, key) = try material(id + "/" + value.currency.rawValue)
        let fd = Darwin.open(folder.appendingPathComponent("ledger.lck").path,
                             O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FinanceError.denied }
        var transferred = false
        defer { if !transferred { Darwin.close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FinanceError.stale }
        let state = try journal(value, in: folder)
        return try child.authorized {
            guard !Task.isCancelled else { throw FinanceError.stale }
            let service = FinanceService(book: Opening(session: child, file: folder.appendingPathComponent("ledger"),
                                                       binding: aad, key: key, journal: state, fd: fd, verified: true))
            transferred = true
            active = service
            return service
        }
    }
}
#endif
