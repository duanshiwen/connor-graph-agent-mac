#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class DevicePackageTests: XCTestCase {
    private typealias Package = SyntheticDevicePackage
    private struct Fixture: Decodable {
        let signerPrivate, recipientPrivate, sourceKey, archive: Data
        let keys: [Data]
    }

    func testPublicVectorAndNativePackages() throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "device-package-v1", withExtension: "json"))
        let raw = try Data(contentsOf: file)
        let context = try JSONDecoder().decode(Package.Context.self, from: raw)
        let fixture = try JSONDecoder().decode(Fixture.self, from: raw)
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: fixture.signerPrivate)
        let recipient = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: fixture.recipientPrivate)
        let expected = Package.Content(source: SymmetricKey(data: fixture.sourceKey), keys: fixture.keys.map { SymmetricKey(data: $0) })
        func validate(_ bytes: Data) throws {
            XCTAssertTrue(try Package.open(bytes, context: context, recipient: recipient) == expected)
        }
        try validate(fixture.archive)
        let first = try Package.seal(expected, context: context, signer: signer)
        let second = try Package.seal(expected, context: context, signer: signer)
        try validate(first)
        try validate(second)
        for range in [8..<40, 40..<72, 72..<84] { XCTAssertTrue(first[range] != second[range]) }
        for index in [0, 8, 40, 72, 84, first.count - 65, first.count - 1] {
            var tampered = first
            tampered[index] ^= 1
            XCTAssertThrowsError(try Package.open(tampered, context: context, recipient: recipient))
        }
        XCTAssertThrowsError(try Package.open(first + Data([0]), context: context, recipient: recipient))
        XCTAssertThrowsError(try Package.open(first, context: context, recipient: .init()))
        XCTAssertThrowsError(try Package.seal(expected, context: context, signer: .init()))
        var bad = context
        bad.recipient = financeID()
        XCTAssertThrowsError(try Package.open(first, context: bad, recipient: recipient))
        bad = context
        bad.epoch = "2"
        XCTAssertThrowsError(try Package.open(first, context: bad, recipient: recipient))
        for version in ["0", "03", "2041", "9223372036854775808"] {
            bad = context
            bad.version = version
            XCTAssertThrowsError(try Package.open(first, context: bad, recipient: recipient))
        }
        for source in [expected.keys[0], SymmetricKey(data: Data(repeating: 0, count: 32))] {
            XCTAssertThrowsError(try Package.seal(.init(source: source, keys: expected.keys), context: context, signer: signer))
        }
        bad = context
        bad.recipientPublic = context.signerPublic
        XCTAssertThrowsError(try Package.seal(expected, context: bad, signer: signer))
        var maximum = context
        maximum.sender = maximum.recipient
        maximum.version = "2040"
        let largest = Package.Content(source: expected.source, keys: (0..<2040).map { _ in SymmetricKey(size: .bits256) })
        let archive = try Package.seal(largest, context: maximum, signer: signer)
        XCTAssertEqual(archive.count, 65476)
        XCTAssertTrue(try Package.open(archive, context: maximum, recipient: recipient) == largest)
        guard let path = ProcessInfo.processInfo.environment["CONNOR_DEVICE_PACKAGE_INTEROP"] else { return }
        guard path.hasPrefix("/") else { throw FinanceError.invalid }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let local = root.appendingPathComponent("mac.bin")
        if !FileManager.default.fileExists(atPath: local.path) {
            try first.write(to: local, options: .withoutOverwriting)
        }
        let files = ["mac", "ios", "android", "harmony", "windows", "linux"].map { root.appendingPathComponent($0 + ".bin") }
        if files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) {
            for file in files { try validate(Data(contentsOf: file)) }
            print("CNFD0001 verified six synthetic packages")
        }
    }
}
#endif
