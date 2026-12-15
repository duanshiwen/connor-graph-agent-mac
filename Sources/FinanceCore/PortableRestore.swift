import Foundation
import CryptoKit
import Darwin

struct PortableFolder: Sendable {
    enum Format: String, CaseIterable, Sendable {
        case complete = "完整原件"
        case parts = "分块原件"
    }

    private let url: URL
    private let scoped: Bool
    let format: Format

    init(picked: URL, format: Format) {
        url = picked
        scoped = true
        self.format = format
    }

    #if FINANCE_ISOLATED_TESTS
    init(isolated: URL, format: Format) {
        url = isolated
        scoped = false
        self.format = format
    }
    #endif

    func access<T>(_ body: (URL) throws -> T) throws -> T {
        guard url.isFileURL, !url.pathComponents.contains(".."),
              !scoped || url.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}

struct PortableReview: Equatable, Sendable {
    let id, epoch: String
    let olderEpoch: Bool
    let balances: [String: Int64]
    let history, active, pending, conflicts, versions: Int
    let missing: [String]
    let verified: Int
}

struct PortableInspection: Sendable {
    let review: PortableReview
    let gaps: [String: [Int]]
    var ready: Bool { review.missing.isEmpty && gaps.isEmpty }
}

struct PortableSlot: Identifiable, Equatable, Sendable {
    let id: String
    let epoch: String?
    let damaged: Bool
}

/// All disk files are ciphertext. A locally sealed ring binds the immutable
/// CNFR and CNFC digests to this account, generation, book and random slot.
struct PortableRestore {
    enum Source {
        case files([String: URL])
        case parts(URL)
        case folder(URL)
    }
    let local: URL
    let session: FinanceSession
    let book: String
    let key: SymmetricKey
    private var directory: URL { local.appendingPathExtension("portable") }
    private var fm: FileManager { .default }

    private func valid(_ id: String) -> Bool {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else { return false }
        return uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
    }

    private func checkDirectory(_ url: URL) throws {
        var info = stat()
        guard url.isFileURL, !url.pathComponents.contains(".."),
              lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw FinanceError.denied }
    }

    func folderInput(_ folder: URL, format: PortableFolder.Format) throws -> (Data, Data, Source) {
        try checkDirectory(folder)
        let ring = try read(folder.appendingPathComponent("keyring.cnfb"), limit: 551_000)
        let ledger = try read(folder.appendingPathComponent("ledger.cnfb"), limit: BackupContainer.maximumFileBytes)
        return (ring, ledger, format == .complete ? .folder(folder) : .parts(folder.appendingPathComponent("parts")))
    }

    func ids() throws -> [String] {
        guard fm.fileExists(atPath: directory.path) else { return [] }
        try checkDirectory(directory)
        return try fm.contentsOfDirectory(atPath: directory.path).filter(valid).sorted()
    }

    private func aad(_ id: String, _ epoch: String) -> Data {
        session.storageBinding + Data("portable_v1/\(book)/\(epoch)/\(id)".utf8)
    }

    // Only this device's local wrapper changes. Original CNFK/CNFR/CNFC
    // ciphertext and the old epoch-bound v1 reader remain untouched.
    private static let wrapper = Data("CNPL0002".utf8)

    private func context(_ id: String) throws -> Data {
        let s = session.scope
        return try JSONEncoder().encode(["portable_slot_v2", s.owner, s.epoch, s.device, book, id])
    }

    private func wrap(_ ring: Data, id: String, epoch: String) throws -> Data {
        let payload = Data((epoch + "\n").utf8) + ring
        guard let sealed = try AES.GCM.seal(payload, using: key, authenticating: context(id)).combined
        else { throw FinanceError.corrupt }
        return Self.wrapper + sealed
    }

    private func unwrap(_ bytes: Data, id: String) throws -> (epoch: String, ring: Data)? {
        guard bytes.starts(with: Self.wrapper) else { return nil }
        let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(Self.wrapper.count))
        let raw = try AES.GCM.open(box, using: key, authenticating: context(id))
        guard let split = raw.prefix(20).firstIndex(of: 10), let epoch = String(data: raw[..<split], encoding: .ascii),
              let source = Int64(epoch), source > 0, String(source) == epoch,
              let current = Int64(session.scope.epoch), source <= current else { throw FinanceError.corrupt }
        return (epoch, Data(raw[(split + 1)...]))
    }

    func slots() throws -> [PortableSlot] {
        try ids().map { id in
            try session.authorized {}
            try Task.checkCancellation()
            do {
                let folder = directory.appendingPathComponent(id)
                try checkDirectory(folder)
                let bytes = try read(folder.appendingPathComponent("ring"), limit: 551_056)
                let epoch = try unwrap(bytes, id: id)?.epoch
                return PortableSlot(id: id, epoch: epoch, damaged: false)
            } catch {
                return PortableSlot(id: id, epoch: nil, damaged: true)
            }
        }
    }

    private func inspect(_ ring: Data, _ ledger: Data, _ material: String, _ epoch: String) throws -> RecoveryKeyring {
        try session.authorized {}
        let scope = session.scope
        guard let source = Int64(epoch), let current = Int64(scope.epoch), source > 0, source <= current
        else { throw FinanceError.denied }
        return try RecoveryKeyring.open(ring, material: material, owner: scope.owner, epoch: epoch, book: book, archive: ledger)
    }

    private func summary(_ view: RecoveryKeyring, _ id: String, _ epoch: String) -> PortableReview {
        let ledger = view.ledger
        return PortableReview(id: id, epoch: epoch, olderEpoch: epoch != session.scope.epoch,
                              balances: ledger.balances, history: ledger.history.count, active: ledger.active.count,
                              pending: ledger.pending?.count ?? 0, conflicts: ledger.conflicts.count, versions: view.version,
                              missing: view.missing, verified: view.verified.count)
    }

    func preview(_ id: String, epoch: String, ring: Data, ledger: Data, material: String) throws -> PortableReview {
        try summary(inspect(ring, ledger, material, epoch), id, epoch)
    }

    private func verify(_ document: String, in view: inout RecoveryKeyring, from source: Source,
                        stage: FileHandle? = nil, check: () throws -> Void) throws -> [Int] {
        try check()
        switch source {
        case .folder(let folder):
            guard valid(document) else { throw FinanceError.invalid }
            try checkDirectory(folder)
            let file = try input(folder.appendingPathComponent(document + ".cnfc"))
            defer { try? file.close() }
            try view.verify(file, document: document, stage: stage, check: check)
            return []
        case .files(let urls):
            guard let url = urls[document] else { throw FinanceError.invalid }
            let file = try input(url)
            defer { try? file.close() }
            try view.verify(file, document: document, stage: stage, check: check)
            return []
        case .parts(let folder):
            return try view.verifyParts(session: session, directory: folder, document: document,
                                        stage: stage, check: check)
        }
    }

    private func scan(_ view: inout RecoveryKeyring, source: Source, check: () throws -> Void) throws -> [String: [Int]] {
        switch source {
        case .folder(let folder):
            try checkDirectory(folder)
        case .files(let urls):
            guard Set(urls.keys) == Set(view.originals.keys) else { throw FinanceError.invalid }
        case .parts(let folder):
            guard folder.isFileURL else { throw FinanceError.invalid }
            try checkDirectory(folder)
        }
        var gaps = [String: [Int]]()
        for document in view.originals.keys.sorted() {
            if case .folder(let folder) = source {
                guard valid(document) else { throw FinanceError.invalid }
                var info = stat()
                if lstat(folder.appendingPathComponent(document + ".cnfc").path, &info) != 0, errno == ENOENT {
                    gaps[document] = []
                    continue
                }
            }
            let missing = try verify(document, in: &view, from: source, check: check)
            if !missing.isEmpty { gaps[document] = missing }
        }
        try check()
        return gaps
    }

    func previewGroup(_ id: String, epoch: String, ring: Data, ledger: Data, material: String,
                      source: Source, check: () throws -> Void) throws -> PortableInspection {
        var view = try inspect(ring, ledger, material, epoch)
        let gaps = try scan(&view, source: source, check: check)
        return PortableInspection(review: summary(view, id, epoch), gaps: gaps)
    }

    private func input(_ url: URL) throws -> FileHandle {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FinanceError.invalid }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw FinanceError.invalid
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func read(_ url: URL, limit: Int) throws -> Data {
        let handle = try input(url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: limit + 1), bytes.count <= limit else { throw FinanceError.corrupt }
        return bytes
    }

    private func reopen(_ folder: URL, id: String, epoch: String, material: String) throws -> PortableReview {
        try checkDirectory(folder)
        let sealed = try read(folder.appendingPathComponent("ring"), limit: 551_056)
        let ring: Data
        if let wrapped = try unwrap(sealed, id: id) {
            guard wrapped.epoch == epoch else { throw FinanceError.denied }
            ring = wrapped.ring
        } else {
            ring = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: aad(id, epoch))
        }
        let ledger = try read(folder.appendingPathComponent("ledger"), limit: BackupContainer.maximumFileBytes)
        var view = try inspect(ring, ledger, material, epoch)
        guard Set(try fm.contentsOfDirectory(atPath: folder.path)) == Set(view.missing + ["ring", "ledger"])
        else { throw FinanceError.corrupt }
        for document in view.missing {
            let file = try input(folder.appendingPathComponent(document))
            defer { try? file.close() }
            try view.verify(file, document: document) {
                try Task.checkCancellation()
                try session.authorized {}
            }
        }
        try session.authorized {}
        return summary(view, id, epoch)
    }

    func open(_ id: String, epoch: String, material: String) throws -> PortableReview {
        guard valid(id) else { throw FinanceError.invalid }
        try checkDirectory(directory)
        return try reopen(directory.appendingPathComponent(id), id: id, epoch: epoch, material: material)
    }

    func commit(_ id: String, epoch: String, ring: Data, ledger: Data, material: String,
                source: Source, capacity: Int, check: () throws -> Void) throws -> PortableReview {
        var view = try inspect(ring, ledger, material, epoch)
        // Authenticate the entire group before creating even a staging directory.
        guard valid(id), try scan(&view, source: source, check: {
                  try session.authorized(writing: true) {}
                  try check()
              }).isEmpty, view.missing.isEmpty
        else { throw FinanceError.invalid }
        let sealed = try wrap(ring, id: id, epoch: epoch)
        try check()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory(directory)
        let stage = directory.appendingPathComponent(".pending-" + financeID())
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        var budget = capacity
        func write(_ name: String, _ action: (FileHandle) throws -> Void) throws {
            let path = stage.appendingPathComponent(name)
            let fd = Darwin.open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw FinanceError.denied }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? output.close() }
            try action(output)
            guard let size = Int(exactly: try output.offset()), size <= budget else { throw CocoaError(.fileWriteOutOfSpace) }
            budget -= size
            try output.synchronize()
        }
        try write("ring") { try $0.write(contentsOf: sealed) }
        try write("ledger") { try $0.write(contentsOf: ledger) }
        for document in view.originals.keys.sorted() {
            try check()
            try write(document) { output in
                let missing = try verify(document, in: &view, from: source, stage: output) {
                    try session.authorized(writing: true) {}
                    try check()
                }
                guard missing.isEmpty else { throw FinanceError.corrupt }
            }
        }
        let review = try reopen(stage, id: id, epoch: epoch, material: material)
        let destination = directory.appendingPathComponent(id)
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw FinanceError.denied }
        defer { Darwin.close(parent) }
        try session.authorized(writing: true) {
            try check()
            guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw FinanceError.stale }
            guard fsync(parent) == 0 else {
                try fm.removeItem(at: destination)
                throw FinanceError.corrupt
            }
        }
        return review
    }
}
