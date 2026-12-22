#if os(macOS)
import AppKit
import SwiftUI
import FinanceCore

/// Only the foreground user's device-local catalogue is available here.
/// The Keychain opens the catalogue key with user presence on every attempt.
@MainActor
public struct AppLocalFinanceWorkspace: View {
    @ObservedObject private var identity: AppUserIdentityStore
    @Environment(\.scenePhase) private var phase
    @State private var host = FinanceWorkspaceHost()
    @State private var grant: FinanceWorkspaceGrant?
    @State private var generation: UInt64 = 0
    @State private var opening: Task<Void, Never>?
    @State private var failed = false

    public init(identity: AppUserIdentityStore) {
        self.identity = identity
    }

    private var owner: UInt? {
        guard phase == .active, !identity.isDeletingAccount,
              let id = identity.currentUser?.id, id > 0, Int64(exactly: id) != nil,
              !identity.syncDeviceID.isEmpty else { return nil }
        return id
    }

    private func lock() {
        generation &+= 1
        opening?.cancel()
        opening = nil
        grant = nil
        failed = false
        host.revoke()
    }

    private func open() {
        guard let owner, opening == nil, !host.isOpen else { return }
        lock()
        let revision = generation
        let device = identity.syncDeviceID
        // LocalBooks binds its private directory, ciphertext and Keychain key
        // to owner, device and epoch. Never share a scope with account sync.
        let localDevice = "mac-local-books-v1:" + device
        let request = FinanceWorkspaceGrant(
            owner: owner, device: localDevice, session: UUID().uuidString,
            epoch: "1", generation: revision, writable: true,
            csvExportEnabled: false, bookingDraftEnabled: false
        )
        opening = Task { @MainActor in
            defer { if revision == generation { opening = nil } }
            guard revision == generation, self.owner == owner,
                  identity.syncDeviceID == device, !Task.isCancelled else { return }
            do {
                // unlockLocalBooks performs the system authentication before
                // returning a usable catalogue. Never expose a pending grant.
                try await host.unlockLocalBooks(request, active: phase == .active, unlocked: NSApp.isActive)
                guard revision == generation else { return }
                guard self.owner == owner, identity.syncDeviceID == device,
                      !Task.isCancelled, NSApp.isActive else { lock(); return }
                grant = request
            } catch {
                guard revision == generation else { return }
                lock()
                failed = true
            }
        }
    }

    public var body: some View {
        Group {
            if let grant, host.isOpen,
               grant.matches(owner: owner, device: "mac-local-books-v1:" + identity.syncDeviceID) {
                host.content(for: grant)
            } else {
                ContentUnavailableView {
                    Label("本机账本", systemImage: "lock.shield")
                } description: {
                    if identity.currentUser == nil {
                        Text("请先登录康纳同学，再验证本机身份。")
                    } else if failed {
                        Text("未能解锁账本。请确认本机已设置登录密码，并允许访问钥匙串。")
                    } else {
                        Text("账本在这台 Mac 上加密保存，不参与账号同步。离开财务页面或切换窗口时自动锁定。")
                    }
                } actions: {
                    if owner != nil {
                        Button(action: open) {
                            Text(opening == nil ? "验证身份，打开或新建账本" : "正在验证身份…")
                                .frame(minHeight: 40)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(opening != nil)
                    }
                }
            }
        }
        .privacySensitive()
        .onDisappear { lock() }
        .onChange(of: phase) { _, next in if next != .active { lock() } }
        .onReceive(identity.$authenticationState.dropFirst()) { _ in lock() }
        .onReceive(identity.$isDeletingAccount) { if $0 { lock() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in lock() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in lock() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in lock() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in lock() }
    }
}
#endif
