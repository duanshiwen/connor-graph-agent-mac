#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ChunkArchiveTests: XCTestCase {
    private struct Vector: Decodable {
        let user, epoch, book, id, key, sha256: String
        let archive, plaintext: Data
    }

    func testAuthenticatedFrames() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "chunked-v1", withExtension: "json"))
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let archive = root.appendingPathComponent("archive")
        let codec = try ChunkArchive(owner: v.user, epoch: v.epoch, book: v.book, document: v.id)
        func verify(_ data: Data, with reader: ChunkArchive) throws -> ChunkArchive.Summary {
            try data.write(to: archive)
            let file = try FileHandle(forReadingFrom: archive)
            defer { try? file.close() }
            return try reader.verify(file, material: v.key)
        }
        XCTAssertEqual(try verify(v.archive, with: codec), .init(size: v.plaintext.count, digest: v.sha256))
        if let directory = ProcessInfo.processInfo.environment["CONNOR_CHUNKED_INTEROP"] {
            let exchange = URL(fileURLWithPath: directory, isDirectory: true)
            let local = exchange.appendingPathComponent("mac.bin")
            let bytes = Data((0..<524307).map { UInt8($0 % 251) })
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let expected = ChunkArchive.Summary(size: bytes.count, digest: digest)
            if FileManager.default.fileExists(atPath: local.path) {
                for name in ["mac", "ios", "android", "harmony", "windows", "linux"] {
                    let packet = try Data(contentsOf: exchange.appendingPathComponent(name + ".bin"))
                    XCTAssertEqual(try verify(packet, with: codec), expected, name)
                }
                for name in ["splice", "reorder"] {
                    let packet = try Data(contentsOf: exchange.appendingPathComponent(name + ".bin"))
                    XCTAssertThrowsError(try verify(packet, with: codec), name)
                }
            } else {
                try bytes.write(to: source)
                try Data().write(to: archive)
                let reader = try FileHandle(forReadingFrom: source)
                let writer = try FileHandle(forWritingTo: archive)
                let result = try codec.seal(reader, to: writer, material: v.key)
                try reader.close()
                try writer.close()
                XCTAssertEqual(result, expected)
                try FileManager.default.copyItem(at: archive, to: local)
            }
        }
        // Re-encrypt the valid synthetic manifest under the first block's nonce.
        // The digest inventory, plaintext and both GCM tags must still match.
        let offset = 12 + v.plaintext.count + 68 + 8
        let manifest = try BackupContainer.open(Data(v.archive.dropFirst(offset)), material: v.key)
        let magic = Data("CNFB0001".utf8)
        let box = try AES.GCM.seal(Data(SHA256.hash(data: manifest)) + manifest,
                                   using: SymmetricKey(data: XCTUnwrap(Data(base64Encoded: v.key))),
                                   nonce: AES.GCM.Nonce(data: v.archive[20..<32]), authenticating: magic)
        let reused = magic + (try XCTUnwrap(box.combined))
        XCTAssertEqual(try BackupContainer.open(reused, material: v.key), manifest)
        XCTAssertThrowsError(try verify(v.archive.prefix(offset) + reused, with: codec))
        let other = try ChunkArchive(owner: v.user, epoch: v.epoch, book: v.book, document: financeID())
        XCTAssertThrowsError(try verify(v.archive, with: other))
        var damaged = v.archive
        damaged[45] ^= 1
        for bad in [damaged, v.archive.dropLast(), v.archive + Data([0])] {
            XCTAssertThrowsError(try verify(bad, with: codec))
        }
        let count = (16 << 20) + 1
        try Data(repeating: 7, count: count).write(to: source)
        try Data().write(to: archive)
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: archive)
        let summary = try codec.seal(input, to: output, material: v.key)
        try input.close()
        try output.close()
        XCTAssertEqual(summary.size, count)
        var large = try Data(contentsOf: archive)
        XCTAssertEqual(try verify(large, with: codec), summary)
        // Same plaintext and valid frame authentication, wrong ciphertext inventory.
        let frame = 262144 + 68 + 4
        let copy = Data(large[8..<(8 + frame)])
        large.replaceSubrange((8 + frame)..<(8 + 2 * frame), with: copy)
        XCTAssertThrowsError(try verify(large, with: codec))
    }
}
#endif
