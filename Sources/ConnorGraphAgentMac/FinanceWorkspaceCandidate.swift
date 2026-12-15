import ConnorGraphAppSupport
import FinanceCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Internal presentation only. The host must supply an explicit finance
/// grant and system lock state. Ordinary account sync never grants access.
struct FinanceWorkspaceCandidate: View {
    @ObservedObject var identity: AppUserIdentityStore
    let grant: FinanceWorkspaceGrant?
    let unlocked: Bool
    let selectedMail: FinanceSelectedMail?
    @Environment(\.scenePhase) private var phase
    @State private var host = FinanceWorkspaceHost()
    @State private var attempt: Task<Void, Never>?
    @State private var failed = false
    @State private var revision = UUID()

    private var access: FinanceWorkspaceGrant? {
        guard phase == .active, unlocked, !identity.isDeletingAccount,
              let grant, grant.matches(owner: identity.currentUser?.id, device: identity.syncDeviceID)
        else { return nil }
        return grant
    }

    private func lock() {
        revision = UUID()
        attempt?.cancel()
        attempt = nil
        failed = false
        host.revoke()
        selectedMail?.revoke()
    }

    var body: some View {
        VStack {
            if let access, !host.isOpen {
                Button("解锁本机账本") {
                    let ticket = revision
                    attempt = Task { @MainActor in
                        guard !Task.isCancelled, ticket == revision, access == self.access else { return }
                        do {
                            try await host.unlock(access, active: phase == .active, unlocked: unlocked, selection: selectedMail)
                        } catch {
                            if ticket == revision { failed = true }
                        }
                        if ticket == revision { attempt = nil }
                    }
                }
                .disabled(attempt != nil)
                if failed { Text("无法解锁，请核对当前账户和设备权限。") }
            }
            host.content(for: access)
        }
        .privacySensitive()
        .onReceive(identity.$authenticationState.dropFirst()) { _ in lock() }
        .onReceive(identity.$isDeletingAccount) { if $0 { lock() } }
        .onChange(of: access) { _, _ in lock() }
        .onDisappear { lock() }
#if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in lock() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in lock() }
#elseif os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in lock() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in lock() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in lock() }
#endif
    }
}
