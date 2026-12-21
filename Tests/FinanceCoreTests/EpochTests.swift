#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class EpochTests: XCTestCase, @unchecked Sendable {
    func testRetriedResetSignsNewChallengeButPreservesOldTarget() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: url) }
        let key = SymmetricKey(size: .bits256)
        let signer = Curve25519.Signing.PrivateKey()
        let device = financeID(), receipt = financeID()
        let scope = FinanceSession.Scope(owner: "42",device: device,session: financeID(),epoch: "1",generation: 1)
        let guard1 = try IsolatedEpoch(scope: scope,file: url,key: key,current: { scope })
        let host = try FinanceSession(scope: scope,foreground: true,unlocked: true,writable: true)
        try host.bind(guard1)
        let book = try host.bookSession()
        func transport(_ identity: FinanceSession.Scope, epoch: String) -> SyntheticFinancePull {
            SyntheticFinancePull(scope: identity,signer: signer) { request in
                if request.path.hasSuffix("/challenge") {
                    return try JSONSerialization.data(withJSONObject: ["code":0,"data":
                        ["userId":"42","challenge":financeID(),"epoch":epoch]])
                }
                XCTAssertThrowsError(try book.authorized {})
                let fields = try JSONDecoder().decode([String:String].self,from: request.body)
                XCTAssertEqual(fields["expectedEpoch"],"1")
                XCTAssertEqual(fields["password"],"synthetic")
                let digest = SHA256.hash(data: request.body).map { String(format:"%02x",$0) }.joined()
                let token = try XCTUnwrap(request.headers["X-Finance-Challenge"])
                let proof = ["finance_v1","42",epoch,device,token,"POST",request.path,digest].joined(separator:"\n")
                let signature = try XCTUnwrap(Data(base64Encoded:request.headers["X-Finance-Signature"] ?? ""))
                XCTAssertTrue(signer.publicKey.isValidSignature(signature,for:Data(proof.utf8)))
                if epoch == "1" { throw SyntheticFinancePull.Failure.transient }
                return try JSONSerialization.data(withJSONObject: ["code":0,"data":["epoch":"2","receipt":receipt]])
            }
        }
        let cancelled = try guard1.preview()
        guard1.cancel()
        do {
            _ = try await guard1.confirm(cancelled,confirmation:"CLEAR FINANCE",transport:transport(scope,epoch:"1"),
                                         reauthenticate: { "synthetic" })
            XCTFail()
        } catch FinanceError.stale {}
        try book.authorized {}
        let first = try guard1.preview()
        do {
            _ = try await guard1.confirm(first,confirmation:"CLEAR FINANCE",transport:transport(scope,epoch:"1"),
                                         reauthenticate: { "synthetic" })
            XCTFail()
        } catch SyntheticFinancePull.Failure.transient {}
        XCTAssertThrowsError(try book.authorized {})
        let next = FinanceSession.Scope(owner:"42",device:device,session:financeID(),epoch:"1",generation:2)
        let guard2 = try IsolatedEpoch(scope:next,file:url,key:key,current:{ next })
        XCTAssertThrowsError(try guard2.check())
        let retry = try guard2.preview()
        XCTAssertTrue(retry.retry)
        let saved = try await guard2.confirm(retry,confirmation:"CLEAR FINANCE",transport:transport(next,epoch:"2"),
                                             reauthenticate: { "synthetic" })
        XCTAssertEqual(saved,receipt)
        XCTAssertThrowsError(try guard1.preview())
        XCTAssertThrowsError(try book.authorized {})
        let fresh = FinanceSession.Scope(owner:"42",device:device,session:financeID(),epoch:"2",generation:3)
        try IsolatedEpoch(scope:fresh,file:url,key:key,current:{ fresh }).check()
        let data = try Data(contentsOf:url)
        XCTAssertNil(data.range(of:Data("synthetic".utf8)))
        XCTAssertNil(data.range(of:Data(receipt.utf8)))
    }
}
#endif
