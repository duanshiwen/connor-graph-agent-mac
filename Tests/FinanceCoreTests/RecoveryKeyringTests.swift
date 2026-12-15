#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class RecoveryKeyringTests: XCTestCase {
    private struct Sample: Decodable {
        let user, epoch, book, key: String
        let archive: Data
        let sourceKey, original: Data?
        let contentKeys: [Data]?
        let originals: [String: String]?
    }

    func testOfflineKeyringAndMissingOriginal() throws {
        func load(_ name: String) throws -> Sample {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
            return try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        }
        let v = try load("keyring-v1"), replay = try load("replay-v4")
        let source = try XCTUnwrap(v.sourceKey), keys = try XCTUnwrap(v.contentKeys)
        let files = try XCTUnwrap(v.originals), bytes = try XCTUnwrap(v.original)
        let id = try XCTUnwrap(files.keys.first)
        func read(_ data: Data, _ key: String, _ ledger: Data) throws -> RecoveryKeyring {
            try RecoveryKeyring.open(data, material: key, owner: v.user, epoch: v.epoch, book: v.book, archive: ledger)
        }
        func write(_ source: Data, _ keys: [Data], _ files: [String: String]) throws -> (sealed: Data, material: String) {
            let archiveKey = try XCTUnwrap(Data(base64Encoded: replay.key))
            return try RecoveryKeyring.seal(owner: v.user, epoch: v.epoch, book: v.book, archive: replay.archive,
                                            originals: files, archiveKey: SymmetricKey(data: archiveKey),
                                            sourceKey: SymmetricKey(data: source), contentKeys: keys.map { SymmetricKey(data: $0) })
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: url) }
        func verify(_ view: inout RecoveryKeyring, _ packet: Data) throws {
            try packet.write(to: url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try view.verify(handle, document: id)
        }
        let fresh = try write(source, keys, files)
        let payload = try BackupContainer.open(v.archive, material: v.key)
        XCTAssertTrue(try BackupContainer.open(fresh.sealed, material: fresh.material) == payload)
        for (data, key) in [(v.archive, v.key), (fresh.sealed, fresh.material)] {
            var view = try read(data, key, replay.archive)
            XCTAssertEqual(view.version, keys.count)
            XCTAssertEqual(view.ledger.active.count, 8)
            XCTAssertEqual(view.missing, [id])
            XCTAssertThrowsError(try verify(&view, bytes.dropLast()))
            XCTAssertEqual(view.missing, [id])
            try verify(&view, bytes)
            XCTAssertTrue(view.missing.isEmpty)
            XCTAssertNotNil(view.verified[id])
        }
        let substituted = try write(source, keys, [id: String(repeating: "a", count: 64)])
        var bound = try read(substituted.sealed, substituted.material, replay.archive)
        XCTAssertThrowsError(try verify(&bound, bytes))
        XCTAssertEqual(bound.missing, [id])
        XCTAssertThrowsError(try write(source, [], files))
        XCTAssertThrowsError(try write(source, keys + [source], files))
        XCTAssertThrowsError(try write(Data(repeating: 0, count: 32), keys, files))
        XCTAssertThrowsError(try read(v.archive, fresh.material, replay.archive))
        XCTAssertThrowsError(try read(v.archive, v.key, replay.archive.dropLast()))
        XCTAssertThrowsError(try RecoveryKeyring.open(v.archive, material: v.key, owner: v.user, epoch: "2",
                                                      book: v.book, archive: replay.archive))
        XCTAssertThrowsError(try RecoveryKeyring.open(v.archive, material: v.key, owner: v.user, epoch: v.epoch,
                                                      book: financeID(), archive: replay.archive))
        let recovery = try XCTUnwrap(Data(base64Encoded: v.key))
        for bad in [payload.dropLast(32), payload + Data([0]), payload.dropLast(32) + recovery] {
            let sealed = try BackupContainer.seal(bad, material: v.key)
            XCTAssertThrowsError(try read(sealed, v.key, replay.archive))
        }
    }
}
#endif
