import Foundation
import SwiftUI
private enum ReminderUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    static func object(_ v: Record,_ k: String) -> Record? { if case let .object(r)? = v[k] { return r }; return nil }
}
@MainActor struct AccountLedgerReminderView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let schedule: String
    private let owner: String
    private let book: String
    @State private var showNotices = false
    @State private var snapshot: ReminderUI.Record = [:]
    @State private var device: ReminderUI.Record = [:]
    @State private var days = "7"
    @State private var dirty = false
    @State private var posting = false
    @State private var failure: String?
    @State private var notificationAllowed = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var generation = 0
    @State private var pending: ReminderUI.Record?
    @State private var requests: [String: String] = [:]
    init(model: AccountLedgerFeatureModel,schedule: String) { self.model = model; self.schedule = schedule; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedScheduleID == schedule && model.scheduleReminderSettings && model.section == "周期计划" && model.detailActive && model.form.isEmpty }
    private var reminder: ReminderUI.Record? { ReminderUI.object(snapshot,"reminder") }
    private var plan: ReminderUI.Record? { ReminderUI.object(snapshot,"plan") }
    private var local: String { ReminderUI.text(device,"deviceId") }
    var body: some View {
        if showNotices { AccountLedgerNoticeView(model: model,schedule: schedule,onBack: { showNotices = false }) } else {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回周期日历").frame(minHeight: ReminderUI.height) }
            Button { showNotices = true } label: { Text("查看投递记录、取消或明确重试").frame(minHeight: ReminderUI.height) }
            Text("周期提醒设置").font(.title2); Text(plan.map { ReminderUI.text($0,"name") } ?? "原计划已删除或尚未到达")
            if let reminder { Text((reminder["enabled"] == .bool(true) ? "提醒设置已启用" : "提醒设置已停用") + " · 归属：" + (ReminderUI.text(reminder,"deviceId") == local ? "本机" : ReminderUI.text(reminder,"deviceId"))) } else { Text("尚未配置提醒") }
            if device["available"] == .bool(true) { Text("本机设备：" + local) } else { Text("本机普通同步设备资料尚不可用，不影响账本操作。") }
            if let plan { Text("提前 \(AccountLedgerImportDraft.integer(plan,"leadDays") ?? 0) 天开始核对本期计划。") }
            Text("通知正文不显示金额、账户或备注。提醒只帮你核对，不自动付款或记账。配置启用不表示已经通知；实际投递还会核对当前归属、同步和系统通知权限。")
            if snapshot["hasVersionConflicts"] == .bool(true) { Text("提醒、计划或账本有版本争议，请先在待核对中处理。") }
            Text(notificationAllowed ? "系统通知已允许；应用运行并完成普通同步后才尝试投递。" : "系统通知尚未允许，不影响手工记账和本期核对。可在系统设置的通知页面允许康纳同学。")
            Button { Task { do { _ = try await AccountLedgerNotificationCoordinator.requestPermission(); notificationAllowed = await AccountLedgerNotificationCoordinator.notificationAllowed(); NotificationCenter.default.post(name: AccountLedgerRuntime.didChange,object: model.runtime) } catch { failure = "暂时无法申请系统通知权限，请检查系统通知设置。" } } } label: { Text("允许系统通知").frame(minHeight: ReminderUI.height) }
            TextField("补提醒天数0–365",text: Binding(get: { days },set: { days = $0; dirty = true })).textFieldStyle(.roundedBorder).frame(minHeight: ReminderUI.height).disabled(snapshot.isEmpty)
            Button { prepare(true) } label: { Text("由本机负责并启用").frame(minHeight: ReminderUI.height) }.disabled(device["available"] != .bool(true) || plan == nil)
            Button { prepare(false) } label: { Text("停用此计划提醒").frame(minHeight: ReminderUI.height) }.disabled(reminder == nil)
            Button { Task { await load(discard: true) } } label: { Text("放弃未保存设置并重新读取").frame(minHeight: ReminderUI.height) }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.task { notificationAllowed = await AccountLedgerNotificationCoordinator.notificationAllowed() }.onChange(of: scenePhase) { phase in if phase == .active { Task { notificationAllowed = await AccountLedgerNotificationCoordinator.notificationAllowed() } } }.disabled(posting).font(.system(size: 14)).task(id: model.dataRevision) { await load() }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("保存提醒设置？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) { if let c = pending { Button("确认保存") { Task { await save(c) } } }; Button("返回",role: .cancel) {} } message: { Text("只变更提醒设置；保留本期核对和全部资金流水。本机将尽力移除不再有效的财务通知，已经显示的通知可能无法收回。后续按当前归属核对。") }
    }
    }
    private func load(discard: Bool = false) async {
        guard current, !posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let schedule = schedule
        do { let data = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { (try service.scheduleReminderSetting(bookID: book,scheduleID: schedule),try service.reminderDevice()) } } }.value; guard !Task.isCancelled, current, generation == expected else { return }; device = data.1; if snapshot.isEmpty || !dirty || discard { snapshot = data.0; days = String(AccountLedgerImportDraft.integer(ReminderUI.object(snapshot,"reminder") ?? [:],"catchUpDays") ?? 7); dirty = false; failure = nil } else { failure = "提醒资料有更新，未保存设置已保留；保存会重新核对版本。" } } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func prepare(_ enabled: Bool) {
        guard current, !posting, !snapshot.isEmpty else { return }; if enabled && device["available"] != .bool(true) { failure = "本机设备资料尚不可用。"; return }; if !enabled && reminder == nil { failure = "尚未配置提醒，无需停用。"; return }; guard let n = Int(days.trimmingCharacters(in: .whitespacesAndNewlines)), (0...365).contains(n) else { failure = "补提醒天数须为0到365的整数。"; return }; pending = ["deviceId": .string(enabled ? local : ReminderUI.text(reminder,"deviceId")),"enabled": .bool(enabled),"catchUpDays": .number(Double(n)),"expectedRevisionId": reminder?["revisionId"] ?? .string("")]
    }
    private func save(_ c: ReminderUI.Record) async {
        guard current, !posting, case let .bool(enabled)? = c["enabled"], let days = AccountLedgerImportDraft.integer(c,"catchUpDays") else { return }; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let schedule = schedule; let target = ReminderUI.text(c,"deviceId"); let revision = ReminderUI.text(c,"expectedRevisionId")
        do { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let identity = try encoder.encode(c).base64EncodedString(); let request = requests[identity] ?? UUID().uuidString; requests[identity] = request; pending = nil; posting = true; _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setScheduleReminder(bookID: book,scheduleID: schedule,deviceID: target,enabled: enabled,catchUpDays: days,expectedRevisionID: revision,requestID: request) } }.value; guard !Task.isCancelled, current, generation == expected else { posting = false; return }; posting = false; dirty = false; model.reload(); await load(discard: true) } catch { posting = false; if current, generation == expected { failure = error.localizedDescription } }
    }
}
