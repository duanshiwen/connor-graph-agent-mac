#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

final class SyntheticRepairAccess: @unchecked Sendable {
    private let session: FinanceSession
    private let publicKey: Data
    private let mutex = NSLock()
    private var enabled: Bool

    init(session: FinanceSession, activeDeviceKey: Data, repairAllowed: Bool) {
        self.session = session
        self.publicKey = activeDeviceKey
        self.enabled = repairAllowed
    }

    func revoke() { mutex.withLock { enabled = false } }

    func check(_ current: FinanceSession, transport: SyntheticFinancePull) throws {
        guard mutex.withLock({ enabled }), current === session, transport.scope == session.scope,
              transport.signer.publicKey.rawRepresentation == publicKey else { throw FinanceError.denied }
    }
}

/// In-process adapter for Go's finance_integration challenge and pull endpoints.
/// The fixture signer is ephemeral and unrelated to real device authorization.
struct SyntheticFinancePull: Sendable {
    enum Failure: Error { case transient }
    struct Request: Sendable {
        let method, path: String
        let headers: [String: String]
        let body: Data
    }
    let scope: FinanceSession.Scope
    let signer: Curve25519.Signing.PrivateKey
    let send: @Sendable (Request) async throws -> Data
    private let prefix = "/api/v1/sync/finance/v1/"

    private func data(_ request: Request, maximum: Int) async throws -> [String: Any] {
        let bytes = try await send(request)
        guard bytes.count <= maximum,
              let response = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let code = response["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(),
              code == 0, let value = response["data"] as? [String: Any] else { throw FinanceError.denied }
        return value
    }

    enum Purpose: String { case pull, lookup, push, repair }

    func challenge(_ purpose: Purpose = .pull) async throws -> String {
        func valid(_ value: String) -> Bool {
            guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return false }
            return uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
        }
        guard valid(scope.device) else { throw FinanceError.invalid }
        let request = Request(method: "POST", path: prefix + "challenge",
                              headers: ["X-Finance-Device": scope.device, "Content-Type": "application/json"],
                              body: try JSONEncoder().encode(["purpose": purpose.rawValue]))
        let result = try await data(request, maximum: 4096)
        guard result["userId"] as? String == scope.owner, result["epoch"] as? String == scope.epoch,
              let token = result["challenge"] as? String, valid(token) else { throw FinanceError.denied }
        return token
    }

    func request(_ token: String, after: Int64, through: Int64?, limit: Int) async throws -> Data {
        var path = prefix + "pull?epoch=\(scope.epoch)&after=\(after)&limit=\(limit)"
        if let through { path += "&through=\(through)" }
        return try await signed(token, method: "GET", path: path, body: Data())
    }

    func post(_ purpose: Purpose, token: String, body: Data) async throws -> Data {
        guard purpose != .pull, body.count <= 4 << 20 else { throw FinanceError.invalid }
        return try await signed(token, method: "POST", path: prefix + purpose.rawValue, body: body)
    }

    private func signed(_ token: String, method: String, path: String, body: Data) async throws -> Data {
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let text = ["finance_v1", scope.owner, scope.epoch, scope.device, token, method, path, digest].joined(separator: "\n")
        let signature = try signer.signature(for: Data(text.utf8)).base64EncodedString()
        let request = Request(method: method, path: path, headers: [
            "Content-Type": "application/json",
            "X-Finance-Device": scope.device, "X-Finance-Challenge": token, "X-Finance-Signature": signature
        ], body: body)
        return try JSONSerialization.data(withJSONObject: await data(request, maximum: 4 << 20),
                                          options: .withoutEscapingSlashes)
    }
}
#endif
