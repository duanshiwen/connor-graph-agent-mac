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
    package var isOpen: Bool { model?.locked == false }
    private var grant: FinanceWorkspaceGrant?
    private var session: FinanceSession?
    private var mail: FinanceSelectedMail?
    private let open: @Sendable (FinanceSession) async throws -> FinanceService

    package init() {
        // Open only an existing encrypted local book. The service owns the
        // Keychain user-presence prompt and verifies its binding on return.
        open = { session in
            try await Task.detached { try FinanceService(session: session) }.value
        }
    }

#if FINANCE_ISOLATED_TESTS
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
        } catch {
            if session === attempt { revoke() }
            throw error
        }
    }

    @ViewBuilder
    package func content(for access: FinanceWorkspaceGrant?) -> some View {
        if let model, access == grant, !model.locked {
            FinanceWorkspace(model: model, selectedMail: mail)
                .id(ObjectIdentifier(model))
        } else {
            ContentUnavailableView("财务已锁定", systemImage: "lock.fill")
        }
    }
}
#endif
