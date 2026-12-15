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
        guard material.utf8.count == 44, var bytes = Data(base64Encoded: material), bytes.count == 32,
              bytes.base64EncodedString() == material else { throw FinanceError.invalid }
        defer { bytes.resetBytes(in: bytes.indices) }
        return SymmetricKey(data: bytes)
    }

    static func seal(_ payload: Data, material: String) throws -> Data {
        guard (1...limit).contains(payload.count) else { throw FinanceError.invalid }
        var body = Data(SHA256.hash(data: payload)) + payload
        defer { body.resetBytes(in: body.indices) }
        let box = try AES.GCM.seal(body, using: key(material), authenticating: magic)
        guard let combined = box.combined else { throw FinanceError.corrupt }
        return magic + combined
    }

    static func open(_ archive: Data, material: String) throws -> Data {
        guard (69...maximumFileBytes).contains(archive.count), archive.starts(with: magic) else {
            throw FinanceError.invalid
        }
        let box = try AES.GCM.SealedBox(combined: archive.dropFirst(magic.count))
        var body = try AES.GCM.open(box, using: key(material), authenticating: magic)
        defer { body.resetBytes(in: body.indices) }
        let payload = Data(body.dropFirst(32))
        guard body.prefix(32).elementsEqual(SHA256.hash(data: payload)) else { throw FinanceError.corrupt }
        return payload
    }
}

struct OriginalBundle {
    static let magic = Data("CNFP0001".utf8)
    private static let limit = 16 << 20
    let archive: Data
    let documents: [String: Data]

    private static func valid(_ name: String) -> Bool {
        guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name else { return false }
        return id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2
    }

    static func encode(archive: Data, ids: [String], read: (String) throws -> Data) throws -> Data {
        guard ids.count <= 4096, archive.starts(with: "CNFB0001".utf8),
              (69...(limit - 16)).contains(archive.count) else { throw FinanceError.invalid }
        var payload = magic
        func number(_ n: Int) { withUnsafeBytes(of: UInt32(n).bigEndian) { payload.append(contentsOf: $0) } }
        number(archive.count)
        payload.append(archive)
        number(ids.count)
        var previous = ""
        for id in ids {
            guard valid(id), previous < id else { throw FinanceError.invalid }
            previous = id
            let bytes = try read(id)
            guard !bytes.isEmpty, bytes.count <= limit - payload.count - 72 else { throw FinanceError.invalid }
            payload.append(contentsOf: id.utf8)
            number(bytes.count)
            payload.append(contentsOf: SHA256.hash(data: bytes))
            payload.append(bytes)
        }
        return payload
    }

    static func decode(_ payload: Data) throws -> Self {
        guard payload.count <= limit, payload.starts(with: magic) else { throw FinanceError.invalid }
        var rest = payload.dropFirst(magic.count)
        func take(_ count: Int) throws -> Data {
            guard count <= rest.count else { throw FinanceError.corrupt }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }
        func number() throws -> Int { try take(4).reduce(0) { ($0 << 8) | Int($1) } }
        let archive = try take(number())
        let count = try number()
        guard archive.count >= 69, archive.starts(with: "CNFB0001".utf8), count <= 4096 else {
            throw FinanceError.corrupt
        }
        var documents = [String: Data]()
        var previous = ""
        for _ in 0..<count {
            guard let id = String(data: try take(36), encoding: .ascii), valid(id), previous < id else {
                throw FinanceError.corrupt
            }
            previous = id
            let length = try number()
            let digest = try take(32)
            let bytes = try take(length)
            guard !bytes.isEmpty, digest.elementsEqual(SHA256.hash(data: bytes)) else { throw FinanceError.corrupt }
            documents[id] = bytes
        }
        guard rest.isEmpty else { throw FinanceError.corrupt }
        return Self(archive: archive, documents: documents)
    }
}
