#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

// One durable barrier per synthetic owner and device, shared across local books.
final class IsolatedEpoch: @unchecked Sendable {
    struct Preview: Sendable, Equatable {
        let id: String
        let retry: Bool
        let expires: ContinuousClock.Instant
    }
    private struct State: Codable {
        var epoch: Int64
        var pending: Bool
        var receipt: String?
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
            if FileManager.default.fileExists(atPath: file.path) { _ = try load() }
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
            guard stored.epoch == version, !stored.pending else { throw FinanceError.locked }
        }
    }

    func preview() throws -> Preview {
        try Self.gate.withLock {
            waiting = nil
            let stored = try load()
            guard stored.epoch == version else { throw FinanceError.stale }
            let ticket = Preview(id: financeID(), retry: stored.pending, expires: .now.advanced(by: .seconds(300)))
            waiting = ticket
            return ticket
        }
    }

    func cancel() { Self.gate.withLock { waiting = nil } }

    private func pending() throws {
        try Task.checkCancellation()
        try Self.gate.withLock {
            let stored = try load()
            guard stored.epoch == version, stored.pending else { throw FinanceError.stale }
        }
    }

    func confirm(_ ticket: Preview, confirmation: String, transport: SyntheticFinancePull,
                 reauthenticate: @Sendable () throws -> String) async throws -> String {
        try Self.gate.withLock {
            defer { waiting = nil }
            let stored = try load()
            guard ticket == waiting, ticket.expires > .now, confirmation == "CLEAR FINANCE",
                  transport.scope == scope, stored.epoch == version, stored.pending == ticket.retry else { throw FinanceError.stale }
            try Task.checkCancellation()
            try store(State(epoch: version, pending: true))
        }
        let response = try await transport.clear(retryEpoch: ticket.retry ? String(version + 1) : nil,
                                                  reauthenticate: reauthenticate, check: { try self.pending() })
        let reply = try JSONDecoder().decode(Reply.self, from: response)
        guard reply.epoch == String(version + 1), let id = UUID(uuidString: reply.receipt),
              id.uuidString.lowercased() == reply.receipt, id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else {
            throw FinanceError.corrupt
        }
        try Task.checkCancellation()
        return try Self.gate.withLock {
            let stored = try load()
            guard stored.epoch == version, stored.pending else { throw FinanceError.stale }
            try store(State(epoch: version + 1, pending: false, receipt: reply.receipt))
            return reply.receipt
        }
    }
}
#endif
