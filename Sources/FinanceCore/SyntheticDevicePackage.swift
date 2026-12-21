#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

// Synthetic interoperability only. Public keys and current scope must come from the host.
enum SyntheticDevicePackage {
    private static let magic = Data("CNFD0001".utf8)
    private static let separator = Data([10])

    struct Context: Codable, Equatable, Sendable {
        var user, epoch, version, sender, recipient: String
        var signerPublic, recipientPublic: Data

        private enum Field: String, CodingKey {
            case user, epoch, version, sender, recipient, signerPublic, recipientPublic
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            func publicKey(_ field: Field) throws -> Data {
                let raw = try fields.decode(String.self, forKey: field)
                guard let bytes = Data(base64Encoded: raw), bytes.base64EncodedString() == raw
                else { throw FinanceError.denied }
                return bytes
            }
            user = try fields.decode(String.self, forKey: .user)
            epoch = try fields.decode(String.self, forKey: .epoch)
            version = try fields.decode(String.self, forKey: .version)
            sender = try fields.decode(String.self, forKey: .sender)
            recipient = try fields.decode(String.self, forKey: .recipient)
            signerPublic = try publicKey(.signerPublic)
            recipientPublic = try publicKey(.recipientPublic)
        }

        fileprivate func validate() throws -> (aad: Data, count: Int) {
            for text in [user, epoch, version] {
                guard let n = Int64(text), n > 0, String(n) == text else { throw FinanceError.denied }
            }
            for id in [sender, recipient] {
                guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
                      uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2 else { throw FinanceError.denied }
            }
            guard let count = Int(version), count <= 2040, signerPublic != recipientPublic,
                  [signerPublic, recipientPublic].allSatisfy({ $0.count == 32 && $0.contains(where: { $0 != 0 }) })
            else { throw FinanceError.denied }
            let lines = ["CNFD0001", user, epoch, version, sender, recipient,
                         signerPublic.base64EncodedString(), recipientPublic.base64EncodedString()]
            return (Data(lines.joined(separator: "\n").utf8), count)
        }
    }

    struct Content: Equatable, Sendable {
        let source: SymmetricKey
        let keys: [SymmetricKey]

        fileprivate func validate(_ count: Int) throws {
            guard keys.count == count else { throw FinanceError.denied }
            var fingerprints = Set<Data>()
            for key in [source] + keys {
                guard key.bitCount == 256, key.withUnsafeBytes({ $0.contains(where: { $0 != 0 }) }) else { throw FinanceError.denied }
                var hash = SHA256()
                key.withUnsafeBytes { hash.update(bufferPointer: $0) }
                guard fingerprints.insert(Data(hash.finalize())).inserted else { throw FinanceError.denied }
            }
        }
    }

    private static func derive(_ shared: SharedSecret, salt: Data, aad: Data) throws -> SymmetricKey {
        guard shared.withUnsafeBytes({ $0.count == 32 && $0.contains(where: { $0 != 0 }) }) else { throw FinanceError.denied }
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: aad, outputByteCount: 32)
    }

    static func seal(_ content: Content, context: Context, signer: Curve25519.Signing.PrivateKey) throws -> Data {
        do {
            let (aad, count) = try context.validate()
            try content.validate(count)
            let temporary = Curve25519.KeyAgreement.PrivateKey()
            let ephemeral = temporary.publicKey.rawRepresentation
            guard signer.publicKey.rawRepresentation == context.signerPublic,
                  ephemeral != context.signerPublic, ephemeral != context.recipientPublic else { throw FinanceError.denied }
            let receiver = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: context.recipientPublic)
            let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let key = try derive(temporary.sharedSecretFromKeyAgreement(with: receiver), salt: salt, aad: aad)
            var raw = Data(capacity: 32 * (count + 1))
            defer { raw.resetBytes(in: raw.indices) }
            for part in [content.source] + content.keys { part.withUnsafeBytes { raw.append(contentsOf: $0) } }
            let box = try AES.GCM.seal(raw, using: key, authenticating: aad)
            guard let combined = box.combined else { throw FinanceError.denied }
            let unsigned = magic + ephemeral + salt + combined
            let signature = try signer.signature(for: aad + separator + unsigned)
            return unsigned + signature
        } catch { throw FinanceError.denied }
    }

    static func open(_ package: Data, context: Context, recipient: Curve25519.KeyAgreement.PrivateKey) throws -> Content {
        do {
            let (aad, count) = try context.validate()
            guard package.count == 164 + 32 * (count + 1), package.starts(with: magic),
                  recipient.publicKey.rawRepresentation == context.recipientPublic else { throw FinanceError.denied }
            let unsigned = package.dropLast(64)
            let signer = try Curve25519.Signing.PublicKey(rawRepresentation: context.signerPublic)
            guard signer.isValidSignature(package.suffix(64), for: aad + separator + unsigned) else { throw FinanceError.denied }
            let ephemeral = unsigned.dropFirst(8).prefix(32)
            guard ephemeral != context.signerPublic, ephemeral != context.recipientPublic else { throw FinanceError.denied }
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeral)
            let salt = unsigned.dropFirst(40).prefix(32)
            let key = try derive(recipient.sharedSecretFromKeyAgreement(with: peer), salt: salt, aad: aad)
            let box = try AES.GCM.SealedBox(combined: unsigned.dropFirst(72))
            var raw = try AES.GCM.open(box, using: key, authenticating: aad)
            defer { raw.resetBytes(in: raw.indices) }
            let keys = (1...count).map { SymmetricKey(data: raw.dropFirst(32 * $0).prefix(32)) }
            let result = Content(source: SymmetricKey(data: raw.prefix(32)), keys: keys)
            try result.validate(count)
            return result
        } catch { throw FinanceError.denied }
    }
}
#endif
