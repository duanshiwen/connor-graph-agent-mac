#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class OfflineRepairTests: XCTestCase {
    private struct Vector: Decodable {
        let user, epoch, book, id, key, sha256: String
        let archive, plaintext: Data
    }
    private func split(_ data: Data) throws -> (frames: [Data], manifest: Data) {
        var offset = 8
        func next() throws -> Data {
            guard data.count - offset >= 4 else { throw FinanceError.corrupt }
            let count = data[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            offset += 4
            guard count <= data.count - offset else { throw FinanceError.corrupt }
            defer { offset += count }
            return data.subdata(in: offset..<(offset + count))
        }
        var parts = [Data]()
        while true {
            let frame = try next()
            if frame.isEmpty { break }
            parts.append(frame)
        }
        let manifest = try next()
        guard offset == data.count else { throw FinanceError.corrupt }
        return (parts, manifest)
    }
    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testReopenRepairAndReverifyCiphertext() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "chunked-v1", withExtension: "json"))
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = FinanceSession.Scope(owner: v.user, device: "d", session: "s", epoch: v.epoch, generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        func open(_ expected: String, _ manifest: Data? = nil, id: String? = nil) throws -> ChunkArchive.OfflineRepair {
            try .init(session: session, owner: v.user, epoch: v.epoch, book: v.book, document: id ?? v.id,
                      expected: expected, material: v.key, directory: root, manifest: manifest)
        }
        let single = try split(v.archive)
        let index = digest(v.archive)
        XCTAssertThrowsError(try open(index, single.manifest, id: financeID()))
        var malformed = try BackupContainer.open(single.manifest, material: v.key)
        malformed.append(10)
        XCTAssertThrowsError(try open(index, BackupContainer.seal(malformed, material: v.key)))
        let wrong = try open(String(repeating: "0", count: 64), single.manifest)
        try wrong.receive(single.frames[0], index: 0)
        XCTAssertThrowsError(try wrong.inspect())
        let valid = try open(index, single.manifest)
        XCTAssertEqual(try valid.inspect().missing, [0])
        try valid.receive(single.frames[0], index: 0)
        XCTAssertEqual(try open(index).inspect().verified?.digest, v.sha256)
        if let directory = ProcessInfo.processInfo.environment["CONNOR_CHUNKED_INTEROP"] {
            let exchange = URL(fileURLWithPath: directory, isDirectory: true)
            let names = ["mac", "ios", "android", "harmony", "windows", "linux"]
            let packets = try names.map { try Data(contentsOf: exchange.appendingPathComponent($0 + ".bin")) }
            let plaintext = Data((0..<524307).map { UInt8($0 % 251) })
            let summary = ChunkArchive.Summary(size: plaintext.count, digest: digest(plaintext))
            for (n, packet) in packets.enumerated() {
                let hash = digest(packet)
                let (parts, manifest) = try split(packet)
                let foreign = try split(packets[(n + 1) % packets.count]).frames[1]
                XCTAssertEqual(parts.count, 3)
                let receiver = try open(hash, manifest)
                try receiver.receive(parts[2], index: 2)
                try receiver.receive(parts[0], index: 0)
                try receiver.receive(parts[0], index: 0)
                XCTAssertEqual(try open(hash).inspect().missing, [1])
                XCTAssertThrowsError(try receiver.receive(foreign, index: 1))
                let folder = root.appendingPathComponent(hash)
                try foreign.write(to: folder.appendingPathComponent("1"))
                var damaged = parts[0]
                damaged[30] ^= 1
                try damaged.write(to: folder.appendingPathComponent("0"))
                let reopened = try open(hash)
                XCTAssertEqual(try reopened.inspect().missing, [0, 1])
                try reopened.receive(parts[0], index: 0)
                try parts[0].write(to: folder.appendingPathComponent("1"))
                XCTAssertThrowsError(try reopened.inspect())
                try reopened.receive(parts[1], index: 1)
                let complete = try open(hash).inspect()
                XCTAssertTrue(complete.missing.isEmpty)
                XCTAssertEqual(complete.verified, summary)
                try Data().write(to: folder.appendingPathComponent("manifest"))
                XCTAssertThrowsError(try reopened.inspect())
                XCTAssertThrowsError(try open(hash))
            }
            print("CNFC0001 verified six resumable ciphertext sets")
        }
        session.revoke()
        XCTAssertThrowsError(try valid.inspect())
        XCTAssertThrowsError(try valid.receive(single.frames[0], index: 0))
        XCTAssertThrowsError(try open(index))
    }
}
#endif
