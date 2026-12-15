#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class BlobTests: XCTestCase {
    private typealias Blob = FinanceBlob
    private struct Vector: Decodable {
        let userId, epoch, keyVersion: String
        let plaintext: Data
        let parts: [FinanceBlob.Part]
    }

    func testSharedBlobVectorAndRepair() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "blob-v1", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let v = try JSONDecoder().decode(Vector.self, from: data)
        let scope = try Blob.Scope(owner: v.userId, epoch: v.epoch, version: v.keyVersion)
        for wrong in [try Blob.Scope(owner: "43", epoch: "1", version: "2"),
                      try Blob.Scope(owner: "42", epoch: "2", version: "2"),
                      try Blob.Scope(owner: "42", epoch: "1", version: "3")] {
            var receiver = try Blob.Receiver(synthetic: data, scope: wrong)
            XCTAssertThrowsError(try receiver.receive(v.parts[0]))
        }
        var receiver = try Blob.Receiver(synthetic: data, scope: scope)
        XCTAssertThrowsError(try receiver.receive(.init(index: "0", envelope: v.parts[1].envelope)))
        XCTAssertThrowsError(try receiver.receive(.init(index: "00", envelope: v.parts[0].envelope)))
        try receiver.receive(v.parts[1])
        try receiver.receive(v.parts[1])
        XCTAssertThrowsError(try receiver.read())
        let envelope = v.parts[0].envelope
        var ciphertext = try XCTUnwrap(Data(base64Encoded: envelope.ciphertext))
        ciphertext[0] ^= 1
        let bad = Blob.Part(index: "0", envelope: .init(alg: envelope.alg, keyVersion: envelope.keyVersion,
                                                        nonce: envelope.nonce, ciphertext: ciphertext.base64EncodedString()))
        XCTAssertThrowsError(try receiver.receive(bad))
        XCTAssertEqual(receiver.missing, [0])
        try receiver.receive(v.parts[0])
        XCTAssertThrowsError(try receiver.receive(bad))
        XCTAssertEqual(try receiver.read(), v.plaintext)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var manifest = try XCTUnwrap(root["manifest"] as? [String: Any])
        let parts = try XCTUnwrap(manifest["parts"] as? [[String: String]])
        manifest["parts"] = Array(parts.reversed())
        root["manifest"] = manifest
        XCTAssertThrowsError(try Blob.Receiver(synthetic: JSONSerialization.data(withJSONObject: root), scope: scope))
        manifest["parts"] = parts
        manifest["sha256"] = String(repeating: "0", count: 64)
        root["manifest"] = manifest
        var wrongHash = try Blob.Receiver(synthetic: JSONSerialization.data(withJSONObject: root), scope: scope)
        for part in v.parts { try wrongHash.receive(part) }
        XCTAssertThrowsError(try wrongHash.read())
        var altered = parts
        altered[0]["sha256"] = String(repeating: "0", count: 64)
        manifest["parts"] = altered
        root["manifest"] = manifest
        var wrongPart = try Blob.Receiver(synthetic: JSONSerialization.data(withJSONObject: root), scope: scope)
        XCTAssertThrowsError(try wrongPart.receive(v.parts[0]))
    }

    func testRandomFileRoundTrip() throws {
        let key = SymmetricKey(size: .bits256)
        let scope = try Blob.Scope(owner: "42", epoch: "1", version: "2")
        let bytes = Data(repeating: 0x5a, count: Blob.chunkSize + 7)
        let a = try Blob.seal(bytes, scope: scope, contentKey: key)
        let b = try Blob.seal(bytes, scope: scope, contentKey: key)
        XCTAssertNotEqual(a.blobId, b.blobId)
        XCTAssertEqual(a.parts.count, 2)
        XCTAssertEqual(Set((a.parts + b.parts).map { $0.envelope.nonce }).count, 4)
        XCTAssertThrowsError(try Blob.Receiver(blobId: b.blobId, sealedMetadata: a.sealedMetadata, scope: scope, contentKey: key))
        XCTAssertThrowsError(try Blob.Receiver(blobId: a.blobId, sealedMetadata: a.sealedMetadata, scope: scope,
                                              contentKey: SymmetricKey(size: .bits256)))
        var r = try Blob.Receiver(blobId: a.blobId, sealedMetadata: a.sealedMetadata, scope: scope, contentKey: key)
        XCTAssertThrowsError(try r.receive(b.parts[0]))
        for part in a.parts { try r.receive(part) }
        XCTAssertEqual(try r.read(), bytes)
        XCTAssertThrowsError(try Blob.seal(bytes, scope: scope, contentKey: key, size: 1))
        XCTAssertThrowsError(try Blob.seal(Data(), scope: scope, contentKey: key))
        for bad in ["0", "-1", "01", "+2", "9223372036854775808"] {
            XCTAssertThrowsError(try Blob.Scope(owner: bad, epoch: "1", version: "2"))
            XCTAssertThrowsError(try Blob.Scope(owner: "42", epoch: bad, version: "2"))
            XCTAssertThrowsError(try Blob.Scope(owner: "42", epoch: "1", version: bad))
        }
    }
}
#endif
