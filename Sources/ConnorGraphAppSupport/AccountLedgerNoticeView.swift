import Foundation
import SwiftUI
private enum NoticeUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ value: Record?,_ key: String) -> String { AccountLedgerContract.text(value ?? [:],key) }
    static func object(_ value: Record,_ key: String) -> Record? { if case let .object(row)? = value[key] { return row }; return nil }
    static func rows(_ value: Record,_ key: String) -> [Record] { guard case let .array(rows)? = value[key] else { return [] }; return rows.compactMap { if case let .object(row) = $0 { return row }; return nil } }
}
@MainActor struct AccountLedgerNoticeView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let schedule: String
    let onBack: () -> Void
    private let owner: String
    private let book: String
    @State private var selected: String?
    @State private var offset = 0
    @State private var historyOffset = 0
    @State private var page: NoticeUI.Record = [:]
    @State private var detail: NoticeUI.Record = [:]
    @State private var reasons: [String: String] = [:]
    @State private var understood: Set<String> = []
    @State private var requests: [String: String] = [:]
    @State private var pending: NoticeUI.Record?
    @State private var posting = false
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel,schedule: String,onBack: @escaping () -> Void) { self.model = model; self.schedule = schedule; self.onBack = onBack; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedScheduleID == schedule && model.scheduleReminderSettings && model.section == "周期计划" && model.detailActive && model.form.isEmpty }
    private var taskKey: String { "\(model.dataRevision)|\(selected ?? "")|\(offset)" }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { if selected == nil { onBack() } else { selected = nil; detail = [:]; historyOffset = 0 } } label: { Text(selected == nil ? "← 返回提醒设置" : "← 返回投递记录").frame(minHeight: NoticeUI.height) }
            Text(selected == nil ? "提醒投递记录" : "提醒投递详情").font(.title2)
            if selected == nil {
                Text("共 \(AccountLedgerImportDraft.integer(page,"totalCount") ?? 0) 期；已提交系统不表示已经显示、读到或付款。")
                ForEach(Array(NoticeUI.rows(page,"rows").enumerated()),id: \.offset) { _,row in
                    Button { selected = NoticeUI.text(row,"id"); detail = [:]; historyOffset = 0 } label: { Text(NoticeUI.text(row,"dueDate") + " · " + NoticeUI.text(row,"deliveryMeaning") + (row["hasVersionConflict"] == .bool(true) ? " · 版本争议" : "")).frame(minHeight: NoticeUI.height) }
                }
                if offset > 0 { Button { offset = max(0,offset - 20) } label: { Text("上一页").frame(minHeight: NoticeUI.height) } }
                if page["hasMore"] == .bool(true) { Button { offset += 20 } label: { Text("下一页").frame(minHeight: NoticeUI.height) } }
            } else if let notice = NoticeUI.object(detail,"notice"), let id = selected, NoticeUI.text(notice,"id") == id {
                Text("原定日期：" + NoticeUI.text(notice,"dueDate")); Text("状态：" + NoticeUI.text(notice,"state") + " · 尝试次数：\(AccountLedgerImportDraft.integer(notice,"attemptNo") ?? 0)"); Text("归属设备：" + NoticeUI.text(notice,"deviceId"))
                Text("submitted 仅表示系统接口接受；attempted 的结果未知，可能已经显示。取消会停止后续投递并尽力移除通知，已显示或读到的内容无法收回。")
                TextField("明确重试的理由",text: Binding(get: { reasons[id] ?? "" },set: { reasons[id] = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: NoticeUI.height)
                Toggle("我知道上次可能已经显示，仍明确要求再提醒一次",isOn: Binding(get: { understood.contains(id) },set: { if $0 { understood.insert(id) } else { understood.remove(id) } })).frame(minHeight: NoticeUI.height)
                if NoticeUI.text(notice,"state") != "cancelled" { Button { prepare(false) } label: { Text("取消本期提醒").frame(minHeight: NoticeUI.height) } }
                if NoticeUI.text(notice,"state") != "reserved" { Button { prepare(true) } label: { Text("明确重试一次（等待同步）").frame(minHeight: NoticeUI.height) }.disabled(!understood.contains(id) || (reasons[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                Button { Task { await load() } } label: { Text("重新读取当前版本（保留理由）").frame(minHeight: NoticeUI.height) }
                let history = Array(NoticeUI.rows(detail,"history").reversed())
                Text("修订历史 · 共 \(history.count) 条").font(.headline)
                ForEach(Array(history.dropFirst(historyOffset).prefix(20).enumerated()),id: \.offset) { _,revision in Text(NoticeUI.text(revision,"recordedAt") + " · " + NoticeUI.text(revision,"state") + " · 尝试 \(AccountLedgerImportDraft.integer(revision,"attemptNo") ?? 0) · " + NoticeUI.text(revision,"revisionId")) }
                if historyOffset > 0 { Button { historyOffset = max(0,historyOffset - 20) } label: { Text("较新修订").frame(minHeight: NoticeUI.height) } }
                if historyOffset + 20 < history.count { Button { historyOffset += 20 } label: { Text("较早修订").frame(minHeight: NoticeUI.height) } }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.disabled(posting).font(.system(size: 14)).task(id: taskKey) { await load() }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("保存本期提醒操作？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) { if let command = pending { Button("确认保存") { Task { await save(command) } } }; Button("返回",role: .cancel) {} } message: { Text("上次可能已经显示。明确重试会增加尝试次数，等待普通同步和资格核对；取消会停止后续投递并尽力移除本机通知。不会付款或记账。") }
    }
    private func load() async {
        guard current else { return }; generation &+= 1; let expected = generation; let target = selected; let offset = offset; let book = book; let schedule = schedule; let owner = owner; let service = model.runtime.service
        do {
            let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> NoticeUI.Record in
                guard let target else { return try service.scheduleNotices(bookID: book,scheduleID: schedule,offset: offset,limit: 20) }
                guard let notice = try service.store.get(collection: "finance_plans",id: target), NoticeUI.text(notice,"bookId") == book, NoticeUI.text(notice,"scheduleId") == schedule, NoticeUI.text(notice,"kind") == "schedule_notice" else { throw AccountLedgerError.invalid("投递记录已删除或目标已变化。") }
                let plan = try service.store.get(collection: "finance_plans",id: schedule); let route = try service.store.get(collection: "finance_plans",id: NoticeUI.text(notice,"reminderId"))
                let occurrence = try service.store.list(collection: "finance_plans",bookID: book).first { NoticeUI.text($0,"kind") == "schedule_occurrence" && NoticeUI.text($0,"scheduleId") == schedule && NoticeUI.text($0,"dueDate") == NoticeUI.text(notice,"dueDate") }
                return ["notice": .object(notice),"plan": plan.map(ConnorJSONValue.object) ?? .null,"route": route.map(ConnorJSONValue.object) ?? .null,"occurrence": occurrence.map(ConnorJSONValue.object) ?? .null,"history": .array(try service.store.history(collection: "finance_plans",id: target).map(ConnorJSONValue.object))]
            } } }.value
            guard !Task.isCancelled,current,generation == expected,selected == target else { return }; if target == nil { page = value } else { detail = value }; failure = nil
        } catch { if current,generation == expected { failure = error.localizedDescription } }
    }
    private func prepare(_ retry: Bool) {
        guard current,!posting,let id = selected,let notice = NoticeUI.object(detail,"notice"),NoticeUI.text(notice,"id") == id else { return }
        guard !retry || understood.contains(id) else { failure = "请先确认上次可能已经显示。"; return }
        var command: NoticeUI.Record = [:]; for key in ["notice","plan","route","occurrence"] { command[key] = detail[key] }; command["retry"] = .bool(retry); command["reason"] = .string(reasons[id] ?? ""); pending = command
    }
    private func save(_ command: NoticeUI.Record) async {
        guard current,!posting,let notice = NoticeUI.object(command,"notice"),case let .bool(retry)? = command["retry"] else { return }
        let expected = generation; let service = model.runtime.service; let book = book; let owner = owner; let id = NoticeUI.text(notice,"id"); let plan = NoticeUI.object(command,"plan"); let route = NoticeUI.object(command,"route"); let occurrence = NoticeUI.object(command,"occurrence"); let reason = NoticeUI.text(command,"reason")
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let intent = try encoder.encode(command).base64EncodedString(); let request = requests[intent] ?? UUID().uuidString; requests[intent] = request; posting = true; pending = nil
            _ = try await Task.detached { try service.store.inContext(expected: owner) { if retry { return try service.retryScheduleNotice(bookID: book,id: id,expectedRevisionID: NoticeUI.text(notice,"revisionId"),expectedPlanRevisionID: NoticeUI.text(plan,"revisionId"),expectedReminderRevisionID: NoticeUI.text(route,"revisionId"),expectedOccurrenceRevisionID: NoticeUI.text(occurrence,"revisionId"),reason: reason,requestID: request) }; return try service.cancelScheduleNotice(bookID: book,id: id,expectedRevisionID: NoticeUI.text(notice,"revisionId"),requestID: request) } }.value
            guard !Task.isCancelled,current,generation == expected else { posting = false; return }; posting = false; reasons.removeValue(forKey: id); understood.remove(id); model.reload(); await load()
        } catch { posting = false; if current,generation == expected { failure = error.localizedDescription } }
    }
}
