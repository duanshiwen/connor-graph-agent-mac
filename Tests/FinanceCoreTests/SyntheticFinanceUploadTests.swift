#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class SyntheticFinanceUploadTests: XCTestCase, @unchecked Sendable {
    private actor Server {
        let key: Curve25519.Signing.PublicKey
        let scope: FinanceSession.Scope
        var token: String?
        var purpose: String?
        var payload: Data?
        var replies: [String?]
        var calls = [String]()
        init(_ key: Curve25519.Signing.PublicKey, _ scope: FinanceSession.Scope, _ replies: [String?]) {
            self.key = key
            self.scope = scope
            self.replies = replies
        }
        func process(_ request: SyntheticFinancePull.Request) throws -> Data {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.headers["X-Finance-Device"], scope.device)
            if request.path.hasSuffix("/challenge") {
                purpose = try JSONDecoder().decode([String: String].self, from: request.body)["purpose"]
                let nonce = financeID()
                token = nonce
                return try JSONSerialization.data(withJSONObject: ["code": 0, "data": [
                    "userId": scope.owner, "epoch": scope.epoch, "challenge": nonce
                ]])
            }
            guard let nonce = token, let path = purpose, !replies.isEmpty,
                  request.headers["X-Finance-Challenge"] == nonce,
                  let signature = request.headers["X-Finance-Signature"], let bytes = Data(base64Encoded: signature)
            else { throw FinanceError.invalid }
            token = nil
            calls.append(path)
            XCTAssertEqual(request.path, "/api/v1/sync/finance/v1/" + path)
            let hash = SHA256.hash(data: request.body).map { String(format: "%02x", $0) }.joined()
            let proof = ["finance_v1", scope.owner, scope.epoch, scope.device, nonce, "POST", request.path, hash].joined(separator: "\n")
            XCTAssertTrue(key.isValidSignature(bytes, for: Data(proof.utf8)))
            if path == "push" {
                if let payload { XCTAssertEqual(request.body, payload) }
                payload = request.body
            }
            guard let reply = replies.removeFirst() else { throw SyntheticFinancePull.Failure.transient }
            return Data("{\"code\":0,\"data\":\(reply)}".utf8)
        }
    }

    func testSignedProbeBeforeRetry() async throws {
        struct Fixture: Decodable { let key: Data }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "envelope-v1", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let key = SymmetricKey(data: try JSONDecoder().decode(Fixture.self, from: data).key)
        let record = try JSONDecoder().decode(FinanceRecord.self, from: data)
        let scope = FinanceSession.Scope(owner: "42", device: financeID(), session: "synthetic", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let store = FinanceService(isolated: Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: [:], liquid: []),
                                   file: FileManager.default.temporaryDirectory.appendingPathComponent(financeID()), session: session)
        let signer = Curve25519.Signing.PrivateKey()
        let id = record.recordId
        let hash = "TtPfBv7M3T2VDra9P4DaO8u0tKZYhEhSiHxj55W9NPc="
        let hit = #"{"records":[{"recordId":"\#(id)","cursor":"7","digest":"\#(hash)"}]}"#
        let miss = #"{"records":[]}"#
        let duplicate = #"{"results":[{"recordId":"\#(id)","cursor":"7","status":"duplicate"}]}"#
        let expired = #"{"results":[{"recordId":"\#(id)","status":"rejected","code":"KEY_EXPIRED"}]}"#
        func run(_ replies: [String?], _ calls: [String], _ result: SyntheticFinanceUpload.Result,
                 version: Int64 = 2, uncertain: Bool = false) async throws {
            let server = Server(signer.publicKey, scope, replies)
            let client = SyntheticFinancePull(scope: scope, signer: signer) { try await server.process($0) }
            let received = try await store.uploadSynthetic(record, key: key, currentVersion: version, scope: scope,
                                                           transport: client, uncertain: uncertain)
            XCTAssertEqual(received, result)
            let paths = await server.calls
            XCTAssertEqual(paths, calls)
        }
        try await run([nil, hit], ["push","lookup"], .received(cursor: 7))
        try await run([nil, miss, duplicate], ["push","lookup","push"], .received(cursor: 7))
        try await run([nil, miss, nil, miss], ["push","lookup","push","lookup"], .missing)
        try await run([expired, miss], ["push","lookup"], .needsRotation)
        try await run([hit], ["lookup"], .received(cursor: 7), version: 3)
        try await run([miss], ["lookup"], .needsRotation, version: 3)
        let conflict = hit.replacingOccurrences(of: hash, with: Data(repeating: 1, count: 32).base64EncodedString())
        try await run([conflict], ["lookup"], .conflict, uncertain: true)
        for bad in [hit.replacingOccurrences(of: id, with: financeID()), hit.replacingOccurrences(of: hash, with: "AA==")] {
            do { try await run([nil, bad], [], .missing); XCTFail() } catch FinanceError.corrupt {}
        }
        let server = Server(signer.publicKey, scope, [nil, hit])
        let client = SyntheticFinancePull(scope: scope, signer: signer) { request in
            let response = try await server.process(request)
            if request.path.hasSuffix("/lookup") { session.revoke() }
            return response
        }
        do { _ = try await store.uploadSynthetic(record, key: key, currentVersion: 2, scope: scope, transport: client); XCTFail() }
        catch FinanceError.locked {}
    }
}
#endif
