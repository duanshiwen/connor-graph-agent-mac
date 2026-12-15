#if canImport(SwiftUI) && canImport(Security)
import SwiftUI

struct LocalBookWorkspace: View {
    let host: FinanceWorkspaceHost
    let books: LocalBooks
    let writable: Bool
    @State private var profiles: [LocalBooks.Profile] = []
    @State private var draft = blank()
    @State private var creating = false
    @State private var preview: LocalBooks.Preview?
    @State private var acknowledged = false
    @State private var busy = false
    @State private var message = ""

    private static func blank() -> LocalBooks.Profile {
        let first = AccountProfile(id: financeID(), kind: .asset, alias: "", suffix: "", day: "", liquid: false)
        let zone = TimeZone.current.identifier
        return LocalBooks.Profile(name: "", zone: TimeZone.knownTimeZoneIdentifiers.contains(zone) ? zone : "Asia/Shanghai",
                                  currency: .CNY, first: first)
    }

    private func reset() {
        creating = false
        preview = nil
        acknowledged = false
        draft = Self.blank()
        message = ""
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy, host.catalogue === books else { return }
        busy = true
        message = ""
        Task { @MainActor in
            defer { busy = false }
            guard host.catalogue === books else { return }
            do { try await work() } catch {
                guard host.catalogue === books else { return }
                preview = nil
                acknowledged = false
                message = "请核对账本、首个账户和本机权限。已有账本不会被覆盖。"
            }
        }
    }

    private func refresh() async throws {
        let values = try await books.list()
        guard host.catalogue === books else { return }
        profiles = values
    }

    var body: some View {
        VStack {
            if let model = host.model {
                VStack {
                    Button { host.backToBooks(books) } label: {
                        Label("切换账本", systemImage: "chevron.backward").frame(minHeight: 48)
                    }
                    FinanceWorkspace(model: model, selectedMail: nil).id(ObjectIdentifier(model))
                }
            } else {
                VStack {
                    HStack {
                        Text("本机账本").font(.headline)
                        Spacer()
                        Button { host.revoke() } label: { Text("锁定").frame(minHeight: 48) }
                    }.padding(.horizontal)
                    Form {
                        if creating {
                            if let preview { review(preview) }
                            else { editor }
                            Button(role: .cancel) {
                                perform {
                                    await books.cancel()
                                    reset()
                                }
                            } label: { Text("取消开通").frame(minHeight: 48) }
                        } else {
                            Section("仅保存在本机 · 同步已关闭") {
                                ForEach(profiles, id: \.id) { profile in
                                    Button {
                                        perform { try await host.choose(profile.id, from: books) }
                                    } label: {
                                        VStack(alignment: .leading) {
                                            Text(profile.name)
                                            Text(profile.currency.rawValue + " · " + profile.zone).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                    }
                                }
                                if writable {
                                    Button { reset(); creating = true } label: {
                                        Label("新建账本", systemImage: "plus").frame(minHeight: 48)
                                    }
                                }
                            }
                        }
                        if busy { ProgressView() }
                        if !message.isEmpty { Text(message) }
                    }.formStyle(.grouped).disabled(busy)
                }
            }
        }
        .privacySensitive()
        .onAppear { perform { try await refresh() } }
        .onChange(of: host.model?.locked) { _, locked in
            if locked == true, host.catalogue === books { host.revoke() }
        }
        .onDisappear {
            if host.catalogue === books { host.revoke() }
            profiles = []
            reset()
        }
    }

    private var editor: some View {
        Group {
            Section("本机保护已解锁") {
                TextField("账本名称", text: $draft.name)
                Picker("时区", selection: $draft.zone) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                Picker("记账币种", selection: $draft.currency) {
                    ForEach(Currency.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                }
            }
            Section("首个账户") {
                AccountFields(profile: $draft.first, currency: draft.currency, creating: true)
            }
            Button {
                perform {
                    let value = try await books.preview(draft)
                    if host.catalogue === books { preview = value }
                }
            } label: { Text("预览开通信息").frame(minHeight: 48) }
        }
    }

    private func review(_ ticket: LocalBooks.Preview) -> some View {
        let value = ticket.profile
        let first = value.first
        return Section("确认开通 · 五分钟内有效") {
            Text(value.name)
            Text(value.zone + " · " + value.currency.rawValue)
            Text((first.kind == .asset ? "资产 · " : "负债 · ") + first.label)
            Text("启用日期 " + first.day)
            if let balance = first.balance, let minor = Int64(balance) {
                Text("期初余额 " + value.currency.rawValue + " " + value.currency.display(minor))
            } else { Text("期初余额未知") }
            if first.liquid { Text("计入流动资金") }
            Toggle("我知道账本仅保存在本机，卸载或丢失设备可能丢失账本，需要独立备份。", isOn: $acknowledged)
            Button {
                perform {
                    try await books.confirm(ticket, localLossAndBackupAcknowledged: acknowledged)
                    reset()
                    try await refresh()
                }
            } label: { Text("确认开通本机账本").frame(minHeight: 48) }
                .disabled(!acknowledged)
        }
    }
}
#endif
