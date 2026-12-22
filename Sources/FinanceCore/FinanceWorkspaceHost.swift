#if canImport(SwiftUI) && canImport(Security)
import SwiftUI

/// A native host supplies its current *verified* grant. Absence of read
/// permission, session expiry and sign-out are represented by a nil grant.
package struct FinanceWorkspaceGrant: Equatable, Sendable {
    let scope: FinanceSession.Scope
    let writable: Bool
    let csvExportEnabled: Bool
    let bookingDraftEnabled: Bool
    package init(owner: UInt, device: String, session: String, epoch: String, generation: UInt64, writable: Bool,
                 csvExportEnabled: Bool = false, bookingDraftEnabled: Bool = false) {
        scope = .init(owner: String(owner), device: device, session: session, epoch: epoch, generation: generation)
        self.writable = writable
        self.csvExportEnabled = csvExportEnabled
        self.bookingDraftEnabled = bookingDraftEnabled
    }

    package func matches(owner: UInt?, device: String) -> Bool {
        guard let owner, owner > 0, Int64(exactly: owner) != nil else { return false }
        return scope.owner == String(owner) && scope.device == device
    }
}

@MainActor
@Observable
package final class FinanceWorkspaceHost {
    private(set) var model: FinanceViewModel?
    private(set) var catalogue: LocalBooks?
    package var isOpen: Bool { catalogue != nil || model?.locked == false }
    private var grant: FinanceWorkspaceGrant?
    private var session: FinanceSession?
    private var mail: FinanceSelectedMail?
    private let open: @Sendable (FinanceSession) async throws -> FinanceService
    private var openBooks: @Sendable (FinanceSession) async throws -> LocalBooks = { session in
        try await Task.detached { try FinanceService.unlockBooks(session: session) }.value
    }

    package init() {
        // Open only an existing encrypted local book. The service owns the
        // Keychain user-presence prompt and verifies its binding on return.
        open = { session in
            try await Task.detached { try FinanceService(session: session) }.value
        }
    }

#if FINANCE_ISOLATED_TESTS
    private var configureSync:((FinanceService)->FinanceSyncScheduler.Pipeline)?
    #if canImport(BackgroundTasks) && os(iOS)
    func injectCiphertextWorker(_ worker:FinanceCiphertextWorker?) {
        if worker==nil {FinanceBackgroundRuntime.revoke();return}
        FinanceBackgroundRuntime.install(worker)
        if worker != nil {try? FinanceBackgroundRuntime.request()}
    }
    #endif
    func injectOngoingSync(_ factory:@escaping (FinanceService)->OngoingFinanceSync) {
        injectSync {factory($0).pipeline()}
    }
    func injectSync(_ factory:@escaping (FinanceService)->FinanceSyncScheduler.Pipeline) {
        configureSync=factory
        if let model {model.syncPipeline=factory(model.serviceForIsolatedHost)}
    }
    func injectBooks(_ loader: @escaping @Sendable (FinanceSession) async throws -> LocalBooks) {
        openBooks = loader
    }

    init(open: @escaping @Sendable (FinanceSession) async throws -> FinanceService) {
        self.open = open
    }
#endif

    package func reconcile(_ access: FinanceWorkspaceGrant?, active: Bool, unlocked: Bool) {
        if !active || !unlocked || access != grant { revoke() }
    }

    package func revoke() {
        session?.revoke()
        mail?.revoke()
        model?.lock()
        if let catalogue { Task { await catalogue.close() } }
        catalogue = nil
        mail = nil
        model = nil
        session = nil
        grant = nil
    }

    package func unlock(_ access: FinanceWorkspaceGrant, active: Bool, unlocked: Bool,
                        selection: FinanceSelectedMail? = nil) async throws {
        revoke()
        guard let owner = Int64(access.scope.owner), owner > 0, !Task.isCancelled
        else { throw FinanceError.denied }
        let attempt = try FinanceSession(scope: access.scope, foreground: active, unlocked: unlocked, writable: access.writable,
                                         csvExportEnabled: access.csvExportEnabled, bookingDraftEnabled: access.bookingDraftEnabled)
        grant = access
        session = attempt
        mail = selection
        do {
            let service = try await open(attempt)
            guard !Task.isCancelled, session === attempt, service.session === attempt else {
                await service.lock()
                throw FinanceError.locked
            }
            try attempt.authorized {}
            model = FinanceViewModel(service: service)
            #if FINANCE_ISOLATED_TESTS
            model?.syncPipeline=configureSync?(service)
            #endif
        } catch {
            if session === attempt { revoke() }
            throw error
        }
    }

    package func unlockLocalBooks(_ access: FinanceWorkspaceGrant, active: Bool, unlocked: Bool) async throws {
        revoke()
        guard let owner = Int64(access.scope.owner), owner > 0, !Task.isCancelled else { throw FinanceError.denied }
        let attempt = try FinanceSession(scope: access.scope, foreground: active, unlocked: unlocked, writable: access.writable,
                                         csvExportEnabled: access.csvExportEnabled, bookingDraftEnabled: access.bookingDraftEnabled)
        grant = access
        session = attempt
        do {
            let books = try await openBooks(attempt)
            guard !Task.isCancelled, session === attempt else {
                await books.close()
                throw FinanceError.locked
            }
            try attempt.authorized {}
            catalogue = books
        } catch {
            if session === attempt { revoke() }
            throw error
        }
    }

    func choose(_ id: String, from books: LocalBooks) async throws {
        guard catalogue === books, model == nil, let session else { throw FinanceError.stale }
        let service = try await books.select(id)
        guard catalogue === books, self.session === session, !Task.isCancelled else {
            await service.lock()
            throw FinanceError.locked
        }
        try service.session.authorized {}
        model = FinanceViewModel(service: service)
        #if FINANCE_ISOLATED_TESTS
        model?.syncPipeline=configureSync?(service)
        #endif
    }

    func backToBooks(_ books: LocalBooks) {
        guard catalogue === books else { return }
        model?.lock()
        model = nil
    }

    @ViewBuilder
    package func content(for access: FinanceWorkspaceGrant?) -> some View {
        if let catalogue, let access, access == grant {
            LocalBookWorkspace(host: self, books: catalogue, writable: access.writable)
                .id(ObjectIdentifier(catalogue))
        } else if let model, access == grant, !model.locked {
            FinanceWorkspace(model: model, selectedMail: mail)
                .id(ObjectIdentifier(model))
        } else {
            ContentUnavailableView("财务已锁定", systemImage: "lock.fill")
        }
    }
}
#endif
