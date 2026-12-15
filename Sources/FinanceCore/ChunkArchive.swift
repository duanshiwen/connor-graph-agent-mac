import Foundation
import CryptoKit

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
