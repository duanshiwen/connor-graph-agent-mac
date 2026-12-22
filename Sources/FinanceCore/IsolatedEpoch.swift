#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

// One durable barrier per synthetic owner and device, shared across local books.
final class IsolatedEpoch: @unchecked Sendable {
    struct Preview: Sendable, Equatable {
        let id: String
        let retry: Bool
        let prior:String?
        let expires: ContinuousClock.Instant
    }
    private struct State: Codable {
        var epoch: Int64
        var pending: Bool
        var receipt: String?
        var needsBinding: Bool?
        var attempt:String?
    }
    private struct Reply: Decodable {
        let epoch, receipt: String
    }
    private static let gate = NSLock()
    let scope: FinanceSession.Scope
    private let key: SymmetricKey
    private let file: URL
    private let binding: Data
    private let version: Int64
    private let current: @Sendable () -> FinanceSession.Scope?
    private var waiting: Preview?
    private var active:String?
    private var reconnect: Reconnect?
    struct Reconnect: Equatable, Sendable {
        let id:String
        let key:Data
        let expires:ContinuousClock.Instant
    }

    init(scope: FinanceSession.Scope, file: URL, key: SymmetricKey, current: @escaping @Sendable () -> FinanceSession.Scope?) throws {
        guard let version = Int64(scope.epoch), version > 0, version < Int64.max, String(version) == scope.epoch,
              key.bitCount == 256, file.isFileURL, scope == current() else { throw FinanceError.denied }
        self.scope = scope
        self.file = file
        self.version = version
        self.current = current
        self.key = key
        binding = try JSONEncoder().encode(["finance_isolated_epoch_v1", scope.owner, scope.device])
        try Self.gate.withLock {
            if FileManager.default.fileExists(atPath: file.path) {
                let prior = try load()
                // Only the authenticated host scope supplies the new epoch.
                if version > prior.epoch && !prior.pending {
                    try store(State(epoch:version,pending:false,needsBinding:true))
                }
            }
            else { try store(State(epoch: version, pending: false)) }
        }
    }

    private func load() throws -> State {
        guard current() == scope, try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
        else { throw FinanceError.denied }
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        return try JSONDecoder().decode(State.self, from: AES.GCM.open(box, using: key, authenticating: binding))
    }

    private func store(_ state: State) throws {
        let body = try JSONEncoder().encode(state)
        guard let data = try AES.GCM.seal(body, using: key, authenticating: binding).combined, current() == scope
        else { throw FinanceError.denied }
        try data.write(to: file, options: .atomic)
    }

    func check() throws {
        try Self.gate.withLock {
            let stored = try load()
            guard stored.epoch == version, !stored.pending, stored.needsBinding != true else { throw FinanceError.locked }
        }
    }

    func preview() throws -> Preview {
        try Self.gate.withLock {
            waiting = nil
            let stored = try load()
            guard stored.epoch == version, stored.needsBinding != true else { throw FinanceError.stale }
            let ticket = Preview(id: financeID(), retry: stored.pending, prior:stored.attempt, expires: .now.advanced(by: .seconds(300)))
            waiting = ticket
            return ticket
        }
    }

    func cancel() { Self.gate.withLock { waiting = nil; reconnect = nil; active=nil } }

    func prepareReconnect(activeKey: Data) throws -> Reconnect {
        try Self.gate.withLock {
            reconnect = nil
            let state = try load()
            guard state.epoch == version, state.needsBinding == true, !state.pending,
                  activeKey.count == 32 else { throw FinanceError.denied }
            let ticket = Reconnect(id:financeID(),key:activeKey,expires:.now.advanced(by:.seconds(120)))
            reconnect = ticket
            return ticket
        }
    }

    func confirmReconnect(_ ticket:Reconnect, transport:SyntheticFinancePull,
                          authorizedKey:@Sendable () -> Data?) async throws {
        try Self.gate.withLock {
            defer { reconnect = nil }
            guard ticket == reconnect, transport.scope == scope,
                  transport.signer.publicKey.rawRepresentation == ticket.key else { throw FinanceError.denied }
        }
        func checkGrant() throws {
            try Task.checkCancellation()
            guard authorizedKey() == ticket.key, ContinuousClock.now < ticket.expires else { throw FinanceError.denied }
        }
        func checkState() throws {
            let state = try load()
            guard state.needsBinding == true, state.epoch == version, !state.pending else { throw FinanceError.stale }
        }
        try checkGrant()
        try Self.gate.withLock { try checkState() }
        let challenge = try await transport.challenge()
        try checkGrant()
        try Self.gate.withLock { try checkState() }
        let data = try await transport.request(challenge,after:0,through:nil,limit:1)
        var probe = FinanceInbox(owner:scope.owner,epoch:scope.epoch)
        try probe.accept(after:"0",data:data)
        guard probe.received <= 1 else { throw FinanceError.corrupt }
        try checkGrant()
        try Self.gate.withLock {
            try checkState()
            try store(State(epoch:version,pending:false))
        }
    }

    private func pending(_ attempt:String) throws {
        try Task.checkCancellation()
        try Self.gate.withLock {
            let stored = try load()
            guard active==attempt,stored.attempt==attempt,stored.epoch == version, stored.pending else { throw FinanceError.stale }
        }
    }

    func confirm(_ ticket: Preview, confirmation: String, transport: SyntheticFinancePull,
                 reauthenticate: @Sendable () throws -> String) async throws -> String {
        try Self.gate.withLock {
            defer { waiting = nil }
            let stored = try load()
            guard ticket == waiting, ticket.expires > .now, confirmation == "CLEAR FINANCE",
                  transport.scope == scope, stored.epoch == version, stored.needsBinding != true, stored.pending == ticket.retry,stored.attempt==ticket.prior else { throw FinanceError.stale }
            try Task.checkCancellation()
            try store(State(epoch: version, pending: true,attempt:ticket.id))
            active=ticket.id
        }
        let response = try await transport.clear(retryEpoch: ticket.retry ? String(version + 1) : nil,
                                                  reauthenticate: reauthenticate, check: { try self.pending(ticket.id) })
        let reply = try JSONDecoder().decode(Reply.self, from: response)
        guard reply.epoch == String(version + 1), let id = UUID(uuidString: reply.receipt),
              id.uuidString.lowercased() == reply.receipt, id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else {
            throw FinanceError.corrupt
        }
        try Task.checkCancellation()
        return try Self.gate.withLock {
            let stored = try load()
            guard active==ticket.id,stored.attempt==ticket.id,stored.epoch == version, stored.pending else { throw FinanceError.stale }
            try store(State(epoch: version + 1, pending: false, receipt: reply.receipt))
            return reply.receipt
        }
    }
}
#endif
