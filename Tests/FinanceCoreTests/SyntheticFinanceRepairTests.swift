#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class SyntheticFinanceRepairTests: XCTestCase, @unchecked Sendable {
    private struct Proof: Decodable, Sendable {
        let token, path, body, proof: String
        let signature: Data
    }

    private struct Vector: Decodable, Sendable {
        let userId, epoch, deviceId: String
        let publicKey: Data
        let repair, pull: Proof
        let reply: [String: String]
        let page: FinanceInbox.Page
    }

    private enum Mode: CaseIterable {
        case repaired, intact, forbidden, missingKey, wrongKey, noCursor, timeout, revoked, legacy, wrongDeviceKey
        case changed, replay, wrongStatus, wrongID, wrongCursor, sender, ciphertext, highWater, empty, more
    }

    private func fixture(_ name: String, directory: String? = nil) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: directory))
        return try Data(contentsOf: url)
    }

    func testAuthenticatedOriginalAndReadback() async throws {
        let v = try JSONDecoder().decode(Vector.self, from: fixture("repair-proof-v1"))
        let linux = try JSONDecoder().decode(FinanceRecord.self, from: fixture("linux", directory: "interop"))
        XCTAssertEqual(linux.envelope, v.page.records.first?.envelope)
        XCTAssertEqual(linux.recordId, v.page.records.first?.recordId)
        struct Key: Decodable { let key: Data }
        let key = SymmetricKey(data: try JSONDecoder().decode(Key.self, from: fixture("envelope-v1")).key)
        let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 71, count: 32))
        XCTAssertEqual(signer.publicKey.rawRepresentation, v.publicKey)
        for mode in Mode.allCases {
            let scope = FinanceSession.Scope(owner: v.userId, device: v.deviceId, session: financeID(), epoch: v.epoch, generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            let grant = SyntheticRepairAccess(session: session, activeDeviceKey: mode == .wrongDeviceKey ? Data() : v.publicKey,
                                              repairAllowed: mode != .forbidden)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
            let inbox = file.appendingPathExtension("inbox")
            defer { try? FileManager.default.removeItem(at: inbox) }
            let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["food": .expense], liquid: [])
            let localKey = SymmetricKey(size: .bits256)
            let service = FinanceService(isolated: journal, file: file, session: session, testKey: localKey)
            if mode == .legacy {
                var old = FinanceInbox(owner: scope.owner, epoch: scope.epoch)
                try old.receive([.init(cursor: "1", record: linux)], owner: scope.owner, epoch: scope.epoch)
                let aad = try JSONEncoder().encode(["finance_inbox_v1", scope.owner, scope.epoch])
                let inboxKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: localKey, salt: session.storageBinding,
                                                       info: aad, outputByteCount: 32)
                let sealed = try AES.GCM.seal(JSONEncoder().encode(old), using: inboxKey, authenticating: aad)
                try XCTUnwrap(sealed.combined).write(to: inbox)
            } else {
                try await service.receivePage(scope: scope, after: "0", data: JSONEncoder().encode(v.page))
            }
            let before = try Data(contentsOf: inbox)
            let transport = SyntheticFinancePull(scope: scope, signer: signer) { request in
                XCTAssertFalse([.forbidden, .wrongKey, .missingKey, .noCursor, .legacy, .wrongDeviceKey].contains(mode))
                XCTAssertEqual(request.headers["X-Finance-Device"], v.deviceId)
                func wrap(_ data: Any) throws -> Data {
                    try JSONSerialization.data(withJSONObject: ["code": 0, "data": data])
                }
                if request.path.hasSuffix("/challenge") {
                    XCTAssertEqual(request.method, "POST")
                    let purpose = try JSONDecoder().decode([String: String].self, from: request.body)["purpose"]
                    XCTAssertTrue(purpose == "repair" || purpose == "pull")
                    let token = purpose == "repair" || mode == .replay ? v.repair.token : v.pull.token
                    return try wrap(["userId": v.userId, "epoch": v.epoch, "challenge": token])
                }
                let repair = request.path == v.repair.path
                let proof = repair ? v.repair : v.pull
                XCTAssertEqual(request.method, repair ? "POST" : "GET")
                XCTAssertEqual(request.path, proof.path)
                XCTAssertEqual(request.body, Data(proof.body.utf8))
                XCTAssertEqual(request.headers["X-Finance-Challenge"], proof.token)
                let header = try XCTUnwrap(request.headers["X-Finance-Signature"])
                let actual = try XCTUnwrap(Data(base64Encoded: header))
                XCTAssertTrue(signer.publicKey.isValidSignature(actual, for: Data(proof.proof.utf8)))
                XCTAssertTrue(signer.publicKey.isValidSignature(proof.signature, for: Data(proof.proof.utf8)))
                if repair {
                    var reply = v.reply
                    switch mode {
                    case .intact: reply["status"] = "intact"
                    case .timeout: throw SyntheticFinancePull.Failure.transient
                    case .wrongID: reply["recordId"] = financeID()
                    case .wrongCursor: reply["cursor"] = "2"
                    case .wrongStatus: reply["status"] = "accepted"
                    case .revoked: grant.revoke()
                    case .changed: try before.write(to: inbox, options: .atomic)
                    default: break
                    }
                    return try wrap(reply)
                }
                let encoded = try JSONEncoder().encode(v.page)
                var page = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                var rows = try XCTUnwrap(page["records"] as? [[String: Any]])
                switch mode {
                case .sender: rows[0]["deviceId"] = financeID()
                case .ciphertext:
                    var envelope = try XCTUnwrap(rows[0]["envelope"] as? [String: String])
                    envelope["ciphertext"] = "AAAA"
                    rows[0]["envelope"] = envelope
                case .highWater: page["highWater"] = "2"
                case .empty: rows = []
                case .more: page["hasMore"] = true
                default: break
                }
                page["records"] = rows
                return try wrap(page)
            }
            let keys = mode == .missingKey ? [:] : ["2": mode == .wrongKey ? SymmetricKey(size: .bits256) : key]
            do {
                if mode == .repaired {
                    let host=try SyntheticInboxAccess(session:session,activeDeviceKey:v.publicKey,transport:transport,
                                                      receiveAllowed:true,repair:grant,keys:keys)
                    let draft=try await service.reviewInbox(host,repair:1)
                    _=try await service.confirmInbox(draft.ticket,access:host)
                } else {
                    try await service.repairSynthetic(cursor: mode == .noCursor ? 2 : 1, keys: keys, access: grant, transport: transport)
                }
                XCTAssertTrue(mode == .repaired || mode == .intact, "\(mode)")
            } catch {
                XCTAssertFalse(mode == .repaired || mode == .intact, "\(mode)")
            }
            if mode == .repaired || mode == .timeout {
                do {
                    try await service.repairSynthetic(cursor: 1, keys: keys, access: grant, transport: transport)
                    XCTFail("accepted used token")
                } catch FinanceError.stale {}
            }
            XCTAssertEqual(try Data(contentsOf: inbox), before)
            let snapshot = try await service.inboxSnapshot()
            XCTAssertEqual(snapshot.received, 1)
            XCTAssertEqual(snapshot.applied, 0)
            let state = try await service.snapshot()
            XCTAssertTrue(state.history.isEmpty)
        }
    }
}
#endif
