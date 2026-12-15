import Foundation
import CryptoKit

enum BackupContainer {
    private static let magic = Data("CNFB0001".utf8)
    private static let limit = 16 * 1024 * 1024
    static let maximumFileBytes = limit + 68

    static func newRecoveryMaterial() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }

    private static func key(_ material: String) throws -> SymmetricKey {
        guard material.utf8.count == 44, let bytes = Data(base64Encoded: material), bytes.count == 32,
              bytes.base64EncodedString() == material else { throw FinanceError.invalid }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ payload: Data, material: String) throws -> Data {
        guard (1...limit).contains(payload.count) else { throw FinanceError.invalid }
        let body = Data(SHA256.hash(data: payload)) + payload
        let box = try AES.GCM.seal(body, using: key(material), authenticating: magic)
        guard let combined = box.combined else { throw FinanceError.corrupt }
        return magic + combined
    }

    static func open(_ archive: Data, material: String) throws -> Data {
        guard (69...maximumFileBytes).contains(archive.count), archive.starts(with: magic) else {
            throw FinanceError.invalid
        }
        let box = try AES.GCM.SealedBox(combined: archive.dropFirst(magic.count))
        let body = try AES.GCM.open(box, using: key(material), authenticating: magic)
        let payload = Data(body.dropFirst(32))
        guard body.prefix(32).elementsEqual(SHA256.hash(data: payload)) else { throw FinanceError.corrupt }
        return payload
    }
}
