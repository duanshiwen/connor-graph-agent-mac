#if FINANCE_ISOLATED_TESTS
import Foundation
import Network

/// Scheduling carries no plaintext and owns no device key. The isolated host
/// must validate epoch and device membership on every pass, before any merge.
@MainActor final class FinanceSyncScheduler {
    enum Signal { case foreground, networkRestored, refresh, backgroundWindow }
    struct Pipeline: Sendable {
        let authorized: @Sendable () -> Bool
        let validateDevice: @Sendable () async throws -> Void
        let pull: @Sendable () async throws -> Void
        let merge: @Sendable () async throws -> Void
        let upload: @Sendable () async throws -> Void
        let transient: @Sendable (any Error) -> Bool
    }
    private var task: Task<Void,Never>?
    private var monitor:NWPathMonitor?
    private var heartbeat:Task<Void,Never>?
    private var generation=UUID()
    private(set) var completed=false
    private(set) var paused=false
    private(set) var running=false
    private var pending=false
    private let pipeline:Pipeline
    init(_ pipeline:Pipeline) { self.pipeline=pipeline }
    func observeNetwork() {
        guard monitor==nil else{return}
        let network=NWPathMonitor()
        network.pathUpdateHandler={ [weak self] path in
            guard path.status == .satisfied else{return}
            Task { @MainActor in self?.signal(.networkRestored) }
        }
        heartbeat=Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(60))}catch{return}
                guard let self else{return}
                self.signal(.refresh)
            }
        }
        monitor=network
        network.start(queue:DispatchQueue(label:"connor.finance.isolated-network"))
    }
    func stop() {
        monitor?.cancel();monitor=nil
        heartbeat?.cancel();heartbeat=nil
        generation=UUID();pending=false;task?.cancel();task=nil;running=false;completed=false
    }
    /// A new grant creates a new scheduler. An authentication failure cannot
    /// be revived by connectivity, refresh, or a system background callback.
    func signal(_ signal:Signal) {
        guard !paused,pipeline.authorized() else { return }
        if running { pending=true;return }
        completed=false
        running=true
        let token=generation
        task=Task { [weak self] in
            guard let self else{return}
            defer { if self.generation==token {self.running=false;self.task=nil} }
            var retries=0
            repeat {
                self.pending=false
                do {
                    try self.check(token)
                    try await self.pipeline.validateDevice()
                    try self.check(token)
                    try await self.pipeline.pull()
                    try self.check(token)
                    try await self.pipeline.merge()
                    try self.check(token)
                    try await self.pipeline.upload()
                    try self.check(token)
                    try await self.pipeline.pull()
                    try self.check(token)
                    try await self.pipeline.merge()
                    try self.check(token)
                    self.completed=true
                    retries=0
                } catch is CancellationError { return }
                catch {
                    guard self.generation==token else{return}
                    guard self.pipeline.authorized(),self.pipeline.transient(error) else {
                        self.paused=true;return
                    }
                    // Exhausted a bounded temporary window. A later signal
                    // continues persisted cursors without issuing a new grant.
                    guard retries<3 else {return}
                    retries+=1
                    do { try await Task.sleep(for:.milliseconds(Int.random(in:200...400)*(1 << retries))) }
                    catch { return }
                    self.pending=true
                }
            } while self.pending && self.generation==token
        }
    }
    private func check(_ token:UUID) throws {
        try Task.checkCancellation()
        guard generation==token,pipeline.authorized() else {throw FinanceError.denied}
    }
}
#endif