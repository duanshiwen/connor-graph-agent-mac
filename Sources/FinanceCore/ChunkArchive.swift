import Foundation
import CryptoKit
import Darwin

// The caller owns both file handles. Write only to fresh staging storage and
// discard the staged file on error. Verification never exports plaintext.
struct ChunkArchive {
    struct Summary: Equatable {
        let size: Int
        let digest: String
    }

    private static let magic = Data("CNFC0001".utf8)
    private static let block = 262144
    private static let manifestLimit = 5 << 20
    private let prefix: Data

    init(owner: String, epoch: String, book: String, document: String) throws {
        guard let user = Int64(owner), user > 0, String(user) == owner,
              let generation = Int64(epoch), generation > 0, String(generation) == epoch
        else { throw FinanceError.invalid }
        for name in [book, document] {
            guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name,
                  id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else { throw FinanceError.invalid }
        }
        prefix = Data("CNFC0001\n\(owner)\n\(epoch)\n\(book)\n\(document)\n".utf8)
    }

    private struct Inventory {
        private var hash = SHA256()
        private var lines = Data()
        private var size = 0
        private var nonces = Set<[UInt8]>()

        mutating func reserveNonce(_ frame: Data) throws {
            // Copy only the nonce so the set never retains complete frame buffers.
            guard frame.count >= 69, nonces.insert(Array(frame.dropFirst(8).prefix(12))).inserted
            else { throw FinanceError.corrupt }
        }

        mutating func append(_ bytes: Data, frame: Data) throws {
            guard size % ChunkArchive.block == 0, size / ChunkArchive.block < 65536, (1...ChunkArchive.block).contains(bytes.count)
            else { throw FinanceError.invalid }
            try reserveNonce(frame)
            size += bytes.count
            hash.update(data: bytes)
            lines.append(contentsOf: Self.hex(SHA256.hash(data: frame)).utf8)
            lines.append(10)
        }

        private static func hex(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }

        func finish(_ prefix: Data) throws -> (Summary, Data) {
            guard size > 0 else { throw FinanceError.invalid }
            let digest = Self.hex(hash.finalize())
            let bytes = prefix + Data("\(size)\n\(digest)\n".utf8) + lines
            guard bytes.count <= ChunkArchive.manifestLimit else { throw FinanceError.invalid }
            return (Summary(size: size, digest: digest), bytes)
        }
    }

    private func read(_ input: FileHandle, _ count: Int, exact: Bool = true) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try input.read(upToCount: count - data.count), !part.isEmpty else { break }
            data.append(part)
        }
        guard !exact || data.count == count else { throw FinanceError.corrupt }
        return data
    }

    func seal(_ input: FileHandle, to output: FileHandle, material: String) throws -> Summary {
        guard try input.offset() == 0, try output.offset() == 0, try output.seekToEnd() == 0 else { throw FinanceError.denied }
        func emit(_ frame: Data) throws {
            let count = UInt32(frame.count).bigEndian
            try output.write(contentsOf: withUnsafeBytes(of: count) { Data($0) })
            if !frame.isEmpty { try output.write(contentsOf: frame) }
        }
        try output.write(contentsOf: Self.magic)
        var index = Inventory()
        while true {
            let data = try read(input, Self.block, exact: false)
            if data.isEmpty { break }
            let frame = try BackupContainer.seal(data, material: material)
            try index.append(data, frame: frame)
            try emit(frame)
        }
        let (summary, bytes) = try index.finish(prefix)
        let manifest = try BackupContainer.seal(bytes, material: material)
        try index.reserveNonce(manifest)
        try emit(Data())
        try emit(manifest)
        try output.synchronize()
        return summary
    }

    func verify(_ input: FileHandle, material: String, expectedCiphertext: String? = nil,
                stage: FileHandle? = nil, check: () throws -> Void = {}) throws -> Summary {
        var ciphertext = SHA256()
        func take(_ count: Int) throws -> Data {
            let bytes = try read(input, count)
            if expectedCiphertext != nil { ciphertext.update(data: bytes) }
            return bytes
        }
        func length() throws -> Int {
            try take(4).reduce(0) { ($0 << 8) | Int($1) }
        }
        func emit(_ frame: Data) throws {
            guard let stage else { return }
            var count = UInt32(frame.count).bigEndian
            try stage.write(contentsOf: withUnsafeBytes(of: &count) { Data($0) })
            try stage.write(contentsOf: frame)
        }
        guard try input.offset() == 0, try take(8) == Self.magic else { throw FinanceError.invalid }
        try stage?.write(contentsOf: Self.magic)
        var index = Inventory()
        while true {
            try check()
            let size = try length()
            if size == 0 { break }
            guard (69...(Self.block + 68)).contains(size) else { throw FinanceError.invalid }
            let frame = try take(size)
            try index.append(BackupContainer.open(frame, material: material), frame: frame)
            try emit(frame)
        }
        let (summary, expected) = try index.finish(prefix)
        guard try length() == expected.count + 68 else { throw FinanceError.corrupt }
        let manifest = try take(expected.count + 68)
        try index.reserveNonce(manifest)
        guard try BackupContainer.open(manifest, material: material) == expected,
              try read(input, 1, exact: false).isEmpty else { throw FinanceError.corrupt }
        if let expectedCiphertext {
            let actual = ciphertext.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual == expectedCiphertext else { throw FinanceError.corrupt }
        }
        try emit(Data())
        try emit(manifest)
        return summary
    }
}

extension ChunkArchive {
    // Each file is already a CNFB0001 frame. Progress is never trusted across reads.
    struct OfflineRepair: CustomStringConvertible, CustomDebugStringConvertible {
        struct Status: Equatable {
            let missing: [Int]
            let verified: Summary?
        }

        private let session: FinanceSession
        private let root: URL
        private let material, expected: String
        private let codec: ChunkArchive
        private let manifest: Data
        private let total: Int
        private let hashes: [String]
        private let readOnly: Bool
        var description: String { "OfflineRepair(redacted)" }
        var debugDescription: String { description }

        private static func isDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        private static func read(_ url: URL, limit: Int) throws -> Data? {
            do {
                let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw FinanceError.denied }
                guard let count = info.fileSize, count <= limit else { return nil }
                let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw FinanceError.denied }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                var actual = stat()
                guard fstat(fd, &actual) == 0, actual.st_mode & S_IFMT == S_IFREG else { throw FinanceError.denied }
                guard let bytes = try file.read(upToCount: limit + 1), bytes.count == count else { return nil }
                return bytes
            } catch CocoaError.fileReadNoSuchFile { return nil }
        }

        init(session: FinanceSession, owner: String, epoch: String, book: String, document: String,
             expected: String, material: String, directory: URL, manifest supplied: Data? = nil,
             readOnly: Bool = false) throws {
            try session.authorized(writing: supplied != nil) {}
            #if !FINANCE_ISOLATED_TESTS
            guard readOnly else { throw FinanceError.denied }
            #endif
            guard session.scope.owner == owner, let source = Int64(epoch), let current = Int64(session.scope.epoch),
                  readOnly ? (supplied == nil && source <= current) : (session.scope.epoch == epoch),
                  Self.isDigest(expected), directory.isFileURL
            else { throw FinanceError.denied }
            self.readOnly = readOnly
            let codec = try ChunkArchive(owner: owner, epoch: epoch, book: book, document: document)
            let root = directory.appendingPathComponent(expected, isDirectory: true)
            let location = root.appendingPathComponent("manifest")
            let manager = FileManager.default
            if manager.fileExists(atPath: root.path) {
                let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isDirectory == true, info.isSymbolicLink != true else { throw FinanceError.denied }
            }
            let saved = try Self.read(location, limit: manifestLimit + 68)
            guard let manifest = supplied ?? saved, saved == nil || saved == manifest,
                  manifest.count <= manifestLimit + 68 else { throw FinanceError.corrupt }
            let clear = try BackupContainer.open(manifest, material: material)
            guard clear.starts(with: codec.prefix),
                  let text = String(data: clear.dropFirst(codec.prefix.count), encoding: .ascii)
            else { throw FinanceError.denied }
            let fields = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard fields.count >= 4, fields.last == "", let size = Int(fields[0]), String(size) == fields[0],
                  (1...(block * 65536)).contains(size), fields.count == 3 + (size + block - 1) / block,
                  fields.dropFirst().dropLast().allSatisfy({ Self.isDigest(String($0)) }) else { throw FinanceError.corrupt }
            let hashes = fields.dropFirst(2).dropLast().map(String.init)
            guard Set(hashes).count == hashes.count else { throw FinanceError.corrupt }
            try session.authorized(writing: supplied != nil) {
                if saved == nil {
                    try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try manifest.write(to: location, options: .withoutOverwriting)
                }
            }
            self.session = session
            self.root = root
            self.material = material
            self.expected = expected
            self.codec = codec
            self.manifest = manifest
            self.total = size
            self.hashes = hashes
        }

        private func check() throws {
            try session.authorized {}
            let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true,
                  try Self.read(root.appendingPathComponent("manifest"), limit: manifest.count) == manifest
            else { throw FinanceError.corrupt }
        }

        private func open(_ bytes: Data, index: Int) throws -> Data {
            guard hashes.indices.contains(index), bytes.count == min(block, total - index * block) + 68,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == hashes[index]
            else { throw FinanceError.corrupt }
            return try BackupContainer.open(bytes, material: material)
        }

        #if FINANCE_ISOLATED_TESTS
        func receive(_ frame: Data, index: Int) throws {
            guard !readOnly else { throw FinanceError.denied }
            try check()
            var clear = try open(frame, index: index)
            defer { clear.resetBytes(in: clear.indices) }
            guard frame.dropFirst(8).prefix(12) != manifest.dropFirst(8).prefix(12) else { throw FinanceError.corrupt }
            let url = root.appendingPathComponent(String(index))
            try session.authorized(writing: true) {
                if try Self.read(url, limit: block + 68) != frame { try frame.write(to: url, options: .atomic) }
            }
        }

        #endif

        func inspect(stage: FileHandle? = nil, validate: () throws -> Void = {}) throws -> Status {
            try check()
            try validate()
            var missing = [Int](), inventory = Inventory(), ciphertext = SHA256()
            var nonces = Set([Data(manifest.dropFirst(8).prefix(12))])
            ciphertext.update(data: magic)
            try stage?.write(contentsOf: magic)
            // Reconstruct the exact length-prefixed container into a streaming hash.
            func emit(_ frame: Data) throws {
                var length = UInt32(frame.count).bigEndian
                withUnsafeBytes(of: &length) { ciphertext.update(bufferPointer: $0) }
                ciphertext.update(data: frame)
                if let stage {
                    try stage.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
                    try stage.write(contentsOf: frame)
                }
            }
            for index in hashes.indices {
                try validate()
                try session.authorized {}
                let url = root.appendingPathComponent(String(index))
                guard let frame = try Self.read(url, limit: block + 68) else { missing.append(index); continue }
                if frame.count >= 69, frame.starts(with: Data("CNFB0001".utf8)),
                   !nonces.insert(Data(frame.dropFirst(8).prefix(12))).inserted { throw FinanceError.corrupt }
                guard var clear = try? open(frame, index: index) else { missing.append(index); continue }
                defer { clear.resetBytes(in: clear.indices) }
                try inventory.append(clear, frame: frame)
                try emit(frame)
            }
            try check()
            try validate()
            if !missing.isEmpty { return Status(missing: missing, verified: nil) }
            let (summary, bytes) = try inventory.finish(codec.prefix)
            try inventory.reserveNonce(manifest)
            try emit(Data())
            try emit(manifest)
            guard summary.size == total, try BackupContainer.open(manifest, material: material) == bytes,
                  ciphertext.finalize().map({ String(format: "%02x", $0) }).joined() == expected else { throw FinanceError.corrupt }
            return try session.authorized { Status(missing: [], verified: summary) }
        }
    }
}
