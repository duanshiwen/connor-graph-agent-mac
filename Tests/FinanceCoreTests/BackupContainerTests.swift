import XCTest
import CryptoKit
@testable import FinanceCore

final class BackupContainerTests: XCTestCase {
    func testSyntheticContainer() throws {
        struct Fixture: Decodable {
            let key: String
            let archive, payload: Data
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "backup-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(try BackupContainer.open(f.archive, material: f.key), f.payload)
        for index in f.archive.indices {
            var corrupt = f.archive
            corrupt[index] ^= 1
            XCTAssertThrowsError(try BackupContainer.open(corrupt, material: f.key))
            XCTAssertThrowsError(try BackupContainer.open(f.archive.prefix(index), material: f.key))
        }
        XCTAssertThrowsError(try BackupContainer.open(f.archive + Data([0]), material: f.key))
        XCTAssertThrowsError(try BackupContainer.open(f.archive, material: BackupContainer.newRecoveryMaterial()))
        let material = BackupContainer.newRecoveryMaterial()
        XCTAssertNotEqual(material, BackupContainer.newRecoveryMaterial())
        let first = try BackupContainer.seal(f.payload, material: material)
        let next = try BackupContainer.seal(f.payload, material: material)
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(try BackupContainer.open(first, material: material), f.payload)
        XCTAssertThrowsError(try BackupContainer.seal(Data(), material: material))
        XCTAssertThrowsError(try BackupContainer.seal(Data(count: (16 << 20) + 1), material: material))
        XCTAssertThrowsError(try BackupContainer.seal(f.payload, material: "not a key"))
        let key = SymmetricKey(data: try XCTUnwrap(Data(base64Encoded: f.key)))
        let magic = Data("CNFB0001".utf8)
        let wrongDigest = try AES.GCM.seal(Data(count: 32) + f.payload, using: key, authenticating: magic)
        let bad = magic + (try XCTUnwrap(wrongDigest.combined))
        XCTAssertThrowsError(try BackupContainer.open(bad, material: f.key))
    }
}
