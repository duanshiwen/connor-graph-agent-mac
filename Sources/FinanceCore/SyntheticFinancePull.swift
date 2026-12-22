#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

// Injected by the isolated host only. Receiving never grants permission to repair.
final class SyntheticInboxAccess: @unchecked Sendable {
    let transport:SyntheticFinancePull
    let repair:SyntheticRepairAccess?
    let keys:[String:SymmetricKey]
    let limit:Int
    private let session:FinanceSession
    private let mutex=NSLock()
    private var enabled=true

    init(session:FinanceSession,activeDeviceKey:Data,transport:SyntheticFinancePull,
         receiveAllowed:Bool,repair:SyntheticRepairAccess?=nil,keys:[String:SymmetricKey]=[:],limit:Int=100) throws {
        guard receiveAllowed,transport.scope==session.scope,transport.signer.publicKey.rawRepresentation==activeDeviceKey,
              (1...100).contains(limit),repair != nil || keys.isEmpty else { throw FinanceError.denied }
        self.session=session
        self.transport=transport
        self.repair=repair
        self.keys=keys
        self.limit=limit
    }

    func revoke() {
        mutex.withLock { enabled=false }
        repair?.revoke()
    }

    func authorized<T>(_ current:FinanceSession,_ action:() throws -> T) throws -> T {
        try mutex.withLock {
            try Task.checkCancellation()
            guard enabled,current === session else { throw FinanceError.denied }
            return try action()
        }
    }
}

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

final class SyntheticPartAccess: @unchecked Sendable {
    private let session:FinanceSession
    private let key:Data
    private let file:String
    private let upload:Bool
    private let mutex=NSLock()
    private var used=[String:ContinuousClock.Instant]()
    private var active=true
    init(_ session:FinanceSession,activeDeviceKey:Data,blobID:String,upload:Bool) {
        self.session=session
        key=activeDeviceKey
        file=blobID
        self.upload=upload
    }
    func revoke() { mutex.withLock { active=false } }
    func check(_ transport:SyntheticFinancePull,_ id:String,_ direction:Bool) throws {
        guard mutex.withLock({ active }),session.scope==transport.scope,id==file,direction==upload,
              key==transport.signer.publicKey.rawRepresentation else { throw FinanceError.denied }
        try session.authorized(writing:upload) {}
    }
    fileprivate func reserve(_ nonce:String,_ expiry:ContinuousClock.Instant) throws {
        try mutex.withLock {
            let now=ContinuousClock.now
            used=used.filter { $0.value>now }
            guard active,expiry>now,used[nonce]==nil else { throw FinanceError.stale }
            used[nonce]=expiry
        }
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
        try await challengeFor(purpose.rawValue, next: nil).token
    }

    private func challengeFor(_ purpose: String, next: String?) async throws -> (token: String, epoch: String) {
        func valid(_ value: String) -> Bool {
            guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return false }
            return uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
        }
        guard valid(scope.device) else { throw FinanceError.invalid }
        let request = Request(method: "POST", path: prefix + "challenge",
                              headers: ["X-Finance-Device": scope.device, "Content-Type": "application/json"],
                              body: try JSONEncoder().encode(["purpose": purpose]))
        let result = try await data(request, maximum: 4096)
        guard result["userId"] as? String == scope.owner, let epoch = result["epoch"] as? String, (epoch == scope.epoch || epoch == next),
              let token = result["challenge"] as? String, valid(token) else { throw FinanceError.denied }
        return (token, epoch)
    }

    // Isolated transport only. A lost reply can move the challenge to the new epoch,
    // but expectedEpoch in the body must always identify the original stream.
    func clear(retryEpoch: String?, reauthenticate: @Sendable () throws -> String,
               check: @Sendable () throws -> Void) async throws -> Data {
        try check()
        let challenge = try await challengeFor("reset", next: retryEpoch)
        try check()
        let password = try reauthenticate()
        guard !password.isEmpty, password.utf8.count <= 4096 else { throw FinanceError.invalid }
        var body = try JSONEncoder().encode(["password": password, "confirmation": "CLEAR FINANCE",
            "publicKey": signer.publicKey.rawRepresentation.base64EncodedString(), "expectedEpoch": scope.epoch])
        defer { body.resetBytes(in: body.indices) }
        try check()
        return try await signed(challenge.token, method: "POST", path: prefix+"reset", body: body, proofEpoch: challenge.epoch)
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

    struct ManifestRequest:Sendable {
        let book:String
        let content:SymmetricKey
        let authorize:@Sendable () throws -> Void
    }

    @discardableResult
    func transfer(_ file: inout FinanceBlob.Receiver, upload: Bool, permission: SyntheticPartAccess,
                  activeVersion:(@Sendable () throws -> String)?=nil,manifest:ManifestRequest?=nil,
                  checkpoint:(@Sendable (FinanceBlob.Part) async throws -> Void)?=nil) async throws -> FinanceRecord? {
        guard upload ? !file.downloadOnly : manifest==nil else { throw FinanceError.denied }
        let version=try activeVersion?() ?? file.transferScope.version
        guard let number=Int64(version),String(number)==version,let fileNumber=Int64(file.transferScope.version),
              number>=fileNumber else { throw FinanceError.invalid }
        let id=file.transferID, identity=file.transferScope
        let count=file.transferCount
        func check() throws {
            try Task.checkCancellation()
            try permission.check(self,id,upload)
            guard scope.owner==identity.owner, scope.epoch==identity.epoch else { throw FinanceError.denied }
            if let activeVersion,try activeVersion() != version { throw FinanceError.stale }
        }
        func exchange(_ method:String,_ suffix:String,_ body:Data) async throws -> [String:Any] {
            try check()
            let path="blobs/"+id+"/"+suffix
            let expiry=ContinuousClock.now.advanced(by:.seconds(120))
            let challenge=try await challengeFor(path,next:nil)
            try check()
            try permission.reserve(challenge.token,expiry)
            let reply=try await signed(challenge.token,method:method,path:prefix+path,body:body)
            try check()
            guard ContinuousClock.now<expiry,let fields=try JSONSerialization.jsonObject(with:reply) as? [String:Any]
            else { throw FinanceError.corrupt }
            return fields
        }
        func gaps(_ source:FinanceBlob.Receiver) async throws -> [Int] {
            var missing=[Int]()
            for start in stride(from:0,to:count,by:100) {
                let indices=Array(start..<min(start+100,count))
                let body=try JSONSerialization.data(withJSONObject:["epoch":scope.epoch,"indices":indices.map(String.init)] as [String:Any])
                let reply=try await exchange("POST","lookup",body)
                guard reply.count==1, let slots=reply["parts"] as? [[String:String]],slots.count==indices.count
                else { throw FinanceError.corrupt }
                for (i,slot) in zip(indices,slots) {
                    guard slot["index"]==String(i) else { throw FinanceError.corrupt }
                    switch slot["status"] {
                    case "missing","corrupt":
                        guard slot.count==2 else { throw FinanceError.corrupt }
                        if slot["status"]=="missing",version != identity.version { throw FinanceError.stale }
                        missing.append(i)
                    case "stored":
                        let e=try source.verifiedPart(i).envelope
                        let bytes=Data(#"{"alg":"\#(e.alg)","keyVersion":"\#(e.keyVersion)","nonce":"\#(e.nonce)","ciphertext":"\#(e.ciphertext)"}"#.utf8)
                        guard slot.count==3,slot["digest"]==Data(SHA256.hash(data:bytes)).base64EncodedString()
                        else { throw FinanceError.corrupt }
                    default: throw FinanceError.corrupt
                    }
                }
            }
            return missing
        }
        try check()
        if upload {
            _=try file.read()
            let missing=try await gaps(file)
            for i in missing {
                struct Payload:Encodable { let epoch:String; let envelope:FinanceRecord.Envelope }
                let body=try JSONEncoder().encode(Payload(epoch:scope.epoch,envelope:file.verifiedPart(i).envelope))
                let reply=try await exchange("PUT","parts/"+String(i),body)
                guard reply.count==1, let status=reply["status"] as? String, ["accepted","duplicate"].contains(status)
                else { throw FinanceError.corrupt }
            }
            if !missing.isEmpty {
                guard try await gaps(file).isEmpty else { throw FinanceError.stale }
            }
        } else {
            for i in file.missing {
                let reply=try await exchange("GET","parts/"+String(i),Data())
                guard reply.count==1, let raw=reply["envelope"] as? [String:String],raw.count==4
                else { throw FinanceError.corrupt }
                let part=try JSONDecoder().decode(FinanceRecord.Envelope.self,from:JSONSerialization.data(withJSONObject:raw))
                try check()
                let received=FinanceBlob.Part(index:String(i),envelope:part)
                try file.receive(received)
                try check()
                try await checkpoint?(received)
            }
            _=try file.read()
        }
        try check()
        guard let manifest else { return nil }
        guard version==identity.version else { throw FinanceError.stale }
        try manifest.authorize()
        let result=try file.sealManifest(book:manifest.book,content:manifest.content)
        try check()
        return result
    }

    func deleteOriginal(_ blob:String,check:@Sendable () throws -> Void) async throws {
        guard UUID(uuidString:blob)?.uuidString.lowercased()==blob else {throw FinanceError.invalid}
        try check()
        let challenge=try await challengeFor("blobs/"+blob,next:nil)
        try check()
        let result=try await signed(challenge.token,method:"DELETE",path:prefix+"blobs/"+blob,
            body:JSONEncoder().encode(["epoch":scope.epoch]))
        try check()
        guard let fields=try JSONSerialization.jsonObject(with:result) as? [String:Any],
              Set(fields.keys)==["deleted"],let deleted=fields["deleted"] as? NSNumber,
              CFGetTypeID(deleted)==CFBooleanGetTypeID(),deleted.boolValue else {throw FinanceError.corrupt}
    }

    private func signed(_ token: String, method: String, path: String, body: Data, proofEpoch: String? = nil) async throws -> Data {
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let text = ["finance_v1", scope.owner, proofEpoch ?? scope.epoch, scope.device, token, method, path, digest].joined(separator: "\n")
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
