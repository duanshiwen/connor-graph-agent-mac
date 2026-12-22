#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class SyntheticFinancePullTests: XCTestCase, @unchecked Sendable {
    func testSharedProof() async throws {
        struct Vector: Decodable, Sendable {
            let userId, epoch, deviceId, challenge, path, proof, signature: String
            let publicKey: Data
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "pull-proof-v1", withExtension: "json"))
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 71, count: 32))
        XCTAssertEqual(signer.publicKey.rawRepresentation, v.publicKey)
        let scope = FinanceSession.Scope(owner: v.userId, device: v.deviceId, session: "test", epoch: v.epoch, generation: 1)
        let client = SyntheticFinancePull(scope: scope, signer: signer) { request in
            XCTAssertEqual(request.path, v.path)
            // CryptoKit may randomize Ed25519 signatures. Verify both signatures
            // over the exact shared proof instead of requiring byte equality.
            let header = try XCTUnwrap(request.headers["X-Finance-Signature"])
            let actual = try XCTUnwrap(Data(base64Encoded: header))
            XCTAssertEqual(actual.base64EncodedString(), header)
            XCTAssertTrue(signer.publicKey.isValidSignature(actual, for: Data(v.proof.utf8)))
            let signature = try XCTUnwrap(Data(base64Encoded: v.signature))
            XCTAssertTrue(signer.publicKey.isValidSignature(signature, for: Data(v.proof.utf8)))
            XCTAssertFalse(signer.publicKey.isValidSignature(signature, for: Data((v.proof + "\n").utf8)))
            return Data(#"{"code":0,"data":{}}"#.utf8)
        }
        _ = try await client.request(v.challenge, after: 1, through: 2, limit: 100)
    }

    private actor Server {
        let device: String
        let publicKey: Curve25519.Signing.PublicKey
        var token: String?
        var paths = [String]()
        var challenges = 0

        init(_ device: String, _ key: Curve25519.Signing.PublicKey) {
            self.device = device
            self.publicKey = key
        }

        func respond(_ request: SyntheticFinancePull.Request, page: Data?, epoch: String) throws -> Data {
            guard request.headers["X-Finance-Device"] == device else { throw FinanceError.invalid }
            if request.method == "POST" {
                XCTAssertEqual(request.path, "/api/v1/sync/finance/v1/challenge")
                XCTAssertEqual(request.body, Data(#"{"purpose":"pull"}"#.utf8))
                let id = financeID()
                token = id
                challenges += 1
                return try JSONSerialization.data(withJSONObject: [
                    "code": 0, "data": ["userId": "42", "epoch": epoch, "challenge": id]
                ])
            }
            guard request.method == "GET", request.body.isEmpty, let id = token,
                  request.headers["X-Finance-Challenge"] == id,
                  let raw = request.headers["X-Finance-Signature"], let signature = Data(base64Encoded: raw)
            else { throw FinanceError.invalid }
            token = nil
            let proof = "finance_v1\n42\n1\n\(device)\n\(id)\nGET\n\(request.path)\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
            guard publicKey.isValidSignature(signature, for: Data(proof.utf8)) else { throw FinanceError.denied }
            paths.append(request.path)
            guard let page else { throw SyntheticFinancePull.Failure.transient }
            return Data(#"{"code":0,"data":"#.utf8) + page + Data("}".utf8)
        }
    }

    func testSignedPullCheckpointRetryAndRevocation() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "posting-pages-v1", withExtension: "json"))
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let pages = try raw.map { try JSONSerialization.data(withJSONObject: $0) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("isolated")
        let signing = Curve25519.Signing.PrivateKey(), local = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: financeID(), session: "test", epoch: "1", generation: 1)
        let server = Server(scope.device, signing.publicKey)
        func open() throws -> FinanceService {
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: [:], liquid: []),
                                  file: file, session: session, testKey: local)
        }
        func transport(_ page: Data?, epoch: String = "1", revoke: FinanceSession? = nil) -> SyntheticFinancePull {
            SyntheticFinancePull(scope: scope, signer: signing) { request in
                let result = try await server.respond(request, page: page, epoch: epoch)
                if request.method == "GET" { revoke?.revoke() }
                return result
            }
        }
        let first = try open()
        let interrupted = SyntheticFinancePull(scope: scope, signer: signing) { request in
            try await server.respond(request, page: request.path.contains("after=0") ? pages[0] : nil, epoch: "1")
        }
        do { _ = try await first.pullSynthetic(scope: scope, transport: interrupted, limit: 2); XCTFail() }
        catch SyntheticFinancePull.Failure.transient {}
        await first.lock()
        let second = try open()
        let checkpoint = try await second.inboxSnapshot()
        XCTAssertEqual(checkpoint.received, 2)
        XCTAssertEqual(checkpoint.highWater, 6)
        let paths = await server.paths
        XCTAssertEqual(paths, ["/api/v1/sync/finance/v1/pull?epoch=1&after=0&limit=2"] +
                       Array(repeating: "/api/v1/sync/finance/v1/pull?epoch=1&after=2&limit=2&through=6", count: 3))
        let count = await server.challenges
        XCTAssertEqual(count, 4)
        var drift = raw[1]
        drift["highWater"] = "7"
        let empty = Data(#"{"records":[],"nextCursor":"2","highWater":"2","hasMore":false}"#.utf8)
        for bad in [transport(pages[2]), transport(empty), transport(try JSONSerialization.data(withJSONObject: drift)),
                    transport(pages[1], epoch: "2"), transport(pages[1], revoke: second.session)] {
            do { _ = try await second.pullSynthetic(scope: scope, transport: bad, limit: 2); XCTFail() } catch {}
            let stable = try await open().inboxSnapshot()
            XCTAssertEqual(stable.received, 2)
            XCTAssertEqual(stable.highWater, 6)
        }
        let last = try open()
        let retry = SyntheticFinancePull(scope: scope, signer: signing) { request in
            try await server.respond(request, page: request.path.contains("after=2") ? pages[1] : pages[2], epoch: "1")
        }
        let partial = try await last.pullSynthetic(scope: scope, transport: retry, limit: 2, pageBudget: 1)
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(partial.received, 4)
        XCTAssertEqual(partial.highWater, 6)
        await last.lock()
        let reopened = try open()
        let grant=try SyntheticInboxAccess(session:reopened.session,activeDeviceKey:signing.publicKey.rawRepresentation,
                                            transport:retry,receiveAllowed:true,limit:2)
        let cancelled=try await reopened.reviewInbox(grant)
        await reopened.cancelInbox(cancelled.ticket)
        do { _=try await reopened.confirmInbox(cancelled.ticket,access:grant);XCTFail() } catch FinanceError.stale {}
        let review=try await reopened.reviewInbox(grant)
        let result=try await reopened.confirmInbox(review.ticket,access:grant)
        XCTAssertTrue(result.contains("6 / 6"))
        do { _=try await reopened.confirmInbox(review.ticket,access:grant);XCTFail() } catch FinanceError.stale {}
        let late=try await reopened.reviewInbox(grant)
        grant.revoke()
        do { _=try await reopened.confirmInbox(late.ticket,access:grant);XCTFail() } catch FinanceError.denied {}
        let final = try await open().inboxSnapshot()
        XCTAssertEqual(final.received, 6)
        XCTAssertEqual(final.applied, 0)
        XCTAssertEqual(final.items.count, 6)
    }
}
#endif
