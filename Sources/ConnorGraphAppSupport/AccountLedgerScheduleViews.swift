import Foundation
import SwiftUI
private enum ScheduleUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ r: Record?,_ k: String) -> String { AccountLedgerContract.text(r ?? [:],k) }
    static func rows(_ r: Record,_ k: String = "rows") -> [Record] { AccountLedgerReviewUI.rows(r,k) }
    static func object(_ r: Record,_ k: String) -> Record? { if case let .object(v)? = r[k] { return v }; return nil }
    static func integer(_ r: Record,_ k: String) -> Int { AccountLedgerImportDraft.integer(r,k) ?? 0 }
    static func status(_ s: String) -> String { s == "active" ? "正在跟踪" : s == "paused" ? "已暂停" : s == "ended" ? "已结束跟踪" : "状态待核对" }
}
@MainActor struct AccountLedgerScheduleListView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    @State private var snapshot: ScheduleUI.Record = [:]
    @State private var failure: String?
    @State private var generation = 0
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.listSection == "周期计划" }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.selectedScheduleID = nil; model.form = "schedule-new"; model.detailActive = true } label: { Text("新建周期计划").frame(maxWidth: .infinity,minHeight: ScheduleUI.height,alignment: .leading) }
            Button { model.includeEndedSchedules.toggle(); model.scheduleListOffset = 0 } label: { Text(model.includeEndedSchedules ? "只看未结束计划" : "包括已结束计划").frame(minHeight: ScheduleUI.height) }
            Text("计划不自动付款；结束跟踪不表示已退订或已还清。")
            ForEach(Array(ScheduleUI.rows(snapshot).enumerated()),id: \.offset) { _,r in Button { model.showSchedule(ScheduleUI.text(r,"id")) } label: { Text(ScheduleUI.text(r,"name") + " · " + ScheduleUI.status(ScheduleUI.text(r,"status"))).frame(maxWidth: .infinity,minHeight: ScheduleUI.height,alignment: .leading) } }
            if snapshot["totalCount"] == .number(0) { Text("还没有符合条件的周期计划。") }
            if model.scheduleListOffset > 0 { Button { model.scheduleListOffset = max(0,model.scheduleListOffset - 30) } label: { Text("上一页计划").frame(minHeight: ScheduleUI.height) } }
            if snapshot["hasMore"] == .bool(true) { Button { model.scheduleListOffset += 30 } label: { Text("下一页计划").frame(minHeight: ScheduleUI.height) } }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task(id: "\(model.dataRevision)|\(model.scheduleListOffset)|\(model.includeEndedSchedules)") { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async { generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let include = model.includeEndedSchedules; let offset = model.scheduleListOffset
        do { let v = try await Task.detached { try service.store.inContext(expected: owner) { try service.schedules(bookID: book,includeEnded: include,offset: offset,limit: 30) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; snapshot = v; failure = nil } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
@MainActor struct AccountLedgerScheduleDetailView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String
    private let book: String
    @State private var snapshot: ScheduleUI.Record = [:]
    @State private var first = "0001-01-01"
    @State private var stop = "10000-01-01"
    @State private var from = "0001-01-01"
    @State private var to = "10000-01-01"
    @State private var offset = 0
    @State private var generation = 0
    @State private var posting = false
    @State private var pending: String?
    @State private var failure: String?
    @State private var requests: [String: String] = [:]
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedScheduleID == id && model.section == "周期计划" && model.detailActive && model.form.isEmpty && model.selectedOccurrenceDate == nil && !model.scheduleReminderSettings }
    private var root: ScheduleUI.Record { ScheduleUI.object(snapshot,"plan") ?? [:] }
    var body: some View { Group { if model.scheduleReminderSettings { AccountLedgerReminderView(model: model,schedule: id).id("reminder|" + owner + "|" + book + "|" + id) } else if let date = model.selectedOccurrenceDate { AccountLedgerOccurrenceView(model: model,schedule: id,date: date).id("occurrence|" + owner + "|" + book + "|" + id + "|" + date) } else { calendarContent } } }
    private var calendarContent: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回计划列表").frame(minHeight: ScheduleUI.height) }
            Text(ScheduleUI.text(root,"name")).font(.title2); Text(ScheduleUI.status(ScheduleUI.text(root,"status")) + " · " + (ScheduleUI.text(root,"scheduleType") == "repayment" ? "还款计划" : "订阅计划"))
            Text(root.isEmpty ? "预计金额正在读取…" : "预计每期：" + ledgerMoney(ScheduleUI.text(root,"expectedMinor"),ScheduleUI.text(root,"currency")) + " " + ScheduleUI.text(root,"currency"))
            Text("每 \(ScheduleUI.integer(root,"intervalMonths")) 个月的 \(ScheduleUI.integer(root,"anchorDay")) 日；短月取月末，下月恢复原锚点。提前 \(ScheduleUI.integer(root,"leadDays")) 天只是提醒设置，不表示已发送通知。")
            Text("有效期：" + ScheduleUI.text(root,"startDate") + " 至 " + ScheduleUI.text(root,"untilExclusive") + "（不含）"); Text("资金账户：" + ScheduleUI.text(root,"fromAccountId") + " → " + ScheduleUI.text(root,"toAccountId")); Text("下列仅为原定日期，不表示已付款、记账或提醒；预计金额不计入实际收支。")
            if snapshot["hasVersionConflicts"] == .bool(true) { Text("账本或计划有版本争议，请先核对；此日历不能作为执行依据。") }
            if !root.isEmpty { if ScheduleUI.text(root,"status") != "ended" { Button { model.form = "schedule-edit" } label: { Text("调整计划").frame(minHeight: ScheduleUI.height) }.disabled(posting) }; ForEach(ScheduleUI.text(root,"status") == "active" ? ["paused","ended"] : ScheduleUI.text(root,"status") == "paused" ? ["active","ended"] : ["active"],id: \.self) { status in Button { pending = status } label: { Text(status == "active" ? "恢复跟踪" : status == "paused" ? "暂停跟踪" : "结束跟踪").frame(minHeight: ScheduleUI.height) }.disabled(posting) } }
            TextField("日历含起日 yyyy-MM-dd",text: $first).frame(minHeight: ScheduleUI.height).textFieldStyle(.roundedBorder); TextField("日历不含止日",text: $stop).frame(minHeight: ScheduleUI.height).textFieldStyle(.roundedBorder)
            Button { from = first; to = stop; Task { await load(0) } } label: { Text("按期间重新读取").frame(minHeight: ScheduleUI.height) }.disabled(posting)
            Button { model.scheduleReminderSettings = true } label: { Text("提醒设置").frame(minHeight: ScheduleUI.height) }.disabled(posting)
            Text("原定事项 · 共 \(ScheduleUI.integer(snapshot,"totalCount")) 期").font(.headline)
            ForEach(Array(ScheduleUI.rows(snapshot).enumerated()),id: \.offset) { _,r in Button { model.selectedOccurrenceDate = ScheduleUI.text(r,"businessDate") } label: { Text(ScheduleUI.text(r,"businessDate") + " · 原定第 \(ScheduleUI.integer(r,"ordinal") + 1) 期 · 查看本期").frame(minHeight: ScheduleUI.height) }.disabled(posting) }
            if offset > 0 { Button { Task { await load(max(0,offset - 20)) } } label: { Text("上一页日期").frame(minHeight: ScheduleUI.height) }.disabled(posting) }
            if snapshot["hasMore"] == .bool(true) { Button { Task { await load(offset + 20) } } label: { Text("下一页日期").frame(minHeight: ScheduleUI.height) }.disabled(posting) }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task(id: model.dataRevision) { await load(offset) }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("变更计划跟踪状态？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) { if let target = pending { Button("确认") { Task { await change(target) } } }; Button("返回",role: .cancel) {} } message: { Text("保留计划历史与全部资金流水；结束跟踪不表示已退订服务或还清欠款。") }
    }
    private func load(_ next: Int) async { guard current, !posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let from = from; let to = to
        do { let v = try await Task.detached { try service.store.inContext(expected: owner) { try service.schedulePreview(bookID: book,id: id,from: from,to: to,offset: next,limit: 20) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; snapshot = v; offset = next; failure = nil } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func change(_ status: String) async { guard current, !posting, !root.isEmpty else { return }; let expected = generation; let revision = ScheduleUI.text(root,"revisionId"); let key = revision + "|" + status; let request = requests[key] ?? UUID().uuidString; requests[key] = request; let service = model.runtime.service; let owner = owner; let book = book; let id = id; pending = nil; posting = true
        do { _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setScheduleStatus(bookID: book,id: id,status: status,expectedRevisionID: revision,requestID: request) } }.value; guard !Task.isCancelled, current, generation == expected else { posting = false; return }; posting = false; model.reload(); await load(offset) } catch { posting = false; if current, generation == expected { failure = error.localizedDescription } }
    }
}
@MainActor struct AccountLedgerScheduleForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    private let id: String?
    private let form: String
    @State private var root: ScheduleUI.Record?
    @State private var accounts: [ScheduleUI.Record] = []
    @State private var name = ""
    @State private var currency = ""
    @State private var type = "subscription"
    @State private var funding = ""
    @State private var target = ""
    @State private var start = ""
    @State private var until = "10000-01-01"
    @State private var anchor = "1"
    @State private var months = "1"
    @State private var lead = "3"
    @State private var amount = "0"
    @State private var loaded = false
    @State private var posting = false
    @State private var failure: String?
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; id = model.selectedScheduleID; form = model.form }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedScheduleID == id && model.section == "周期计划" && model.form == form && model.detailActive }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回计划").frame(minHeight: ScheduleUI.height) }; Text(id == nil ? "新建周期计划" : "调整周期计划").font(.title2); Text("这里只安排预计日期和金额，不付款、不生成分录。")
            if loaded { TextField("计划名称",text: $name).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height)
                if id == nil { Picker("计划类型",selection: $type) { Text("订阅").tag("subscription"); Text("还款").tag("repayment") }.frame(minHeight: ScheduleUI.height).onChange(of: type) { _,_ in funding = ""; target = "" } } else { Text(type == "repayment" ? "还款计划" : "订阅计划") }
                Picker("资金账户",selection: $funding) { Text("请选择").tag(""); ForEach(Array(accounts.filter { ScheduleUI.text($0,"id") != book + "_receivable" && (ScheduleUI.text($0,"accountType") == "asset" || type == "subscription" && ScheduleUI.text($0,"accountType") == "liability") }.enumerated()),id: \.offset) { _,a in Text(ScheduleUI.text(a,"name")).tag(ScheduleUI.text(a,"id")) } }.frame(minHeight: ScheduleUI.height)
                Picker("支出分类 / 负债账户",selection: $target) { Text("请选择").tag(""); ForEach(Array(accounts.filter { ScheduleUI.text($0,"accountType") == (type == "subscription" ? "expense" : "liability") }.enumerated()),id: \.offset) { _,a in Text(ScheduleUI.text(a,"name")).tag(ScheduleUI.text(a,"id")) } }.frame(minHeight: ScheduleUI.height)
                TextField("首期日期 yyyy-MM-dd",text: $start).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height); TextField("不含止日，长期10000-01-01",text: $until).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height); TextField("月内锚点1–31",text: $anchor).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height); TextField("间隔月数1–120",text: $months).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height); TextField("提前天数0–365",text: $lead).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height); TextField("预计每期金额（\(currency)，可填0）",text: $amount).textFieldStyle(.roundedBorder).frame(minHeight: ScheduleUI.height)
                Button { Task { await save() } } label: { Text(posting ? "保存中…" : "保存计划").frame(minHeight: ScheduleUI.height) }
            } else { Text("正在读取账户…") }; if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).disabled(posting).task { await load() }
    }
    private func load() async { let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let data = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () -> (ScheduleUI.Record,[ScheduleUI.Record],ScheduleUI.Record?) in guard let b = try service.store.get(collection: "finance_books",id: book) else { throw AccountLedgerError.invalid("找不到账本。") }; return (b,try service.store.list(collection: "finance_accounts",bookID: book),try id.flatMap { try service.store.get(collection: "finance_plans",id: $0) }) } } }.value; guard !Task.isCancelled, current else { return }; if id != nil && data.2 == nil { throw AccountLedgerError.invalid("计划已删除或尚未到达。") }; root = data.2; accounts = data.1.filter { $0["archived"] != .bool(true) }; currency = ScheduleUI.text(data.0,"currency"); let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: ScheduleUI.text(data.0,"timeZone")) ?? .gmt; formatter.dateFormat = "yyyy-MM-dd"; let today = formatter.string(from: Date()); name = root.map { ScheduleUI.text($0,"name") } ?? model.scheduleSuggestion?.name ?? "每月订阅"; type = root.map { ScheduleUI.text($0,"scheduleType") } ?? "subscription"; funding = ScheduleUI.text(root,"fromAccountId"); target = ScheduleUI.text(root,"toAccountId"); start = root.map { ScheduleUI.text($0,"startDate") } ?? today; until = root.map { ScheduleUI.text($0,"untilExclusive") } ?? "10000-01-01"; anchor = root.map { String(ScheduleUI.integer($0,"anchorDay")) } ?? model.scheduleSuggestion?.day ?? String(today.suffix(2)); if root == nil,let proposal = model.scheduleSuggestion,let day = Int(proposal.day),let now = formatter.date(from:today) {
                var calendar = Calendar(identifier:.gregorian)
                calendar.timeZone = formatter.timeZone
                for offset in 0...1 {
                    guard let month = calendar.date(byAdding:.month,value:offset,to:now),
                          let range = calendar.range(of:.day,in:.month,for:month) else { continue }
                    let dueDay = min(day,range.count)
                    if let due = calendar.date(byAdding:.day,value:dueDay-calendar.component(.day,from:month),to:month),due >= now {
                        start = formatter.string(from:due)
                        break
                    }
                }
            }
            model.scheduleSuggestion = nil; months = root.map { String(ScheduleUI.integer($0,"intervalMonths")) } ?? "1"; lead = root.map { String(ScheduleUI.integer($0,"leadDays")) } ?? "3"; amount = root.map { ledgerMoney(ScheduleUI.text($0,"expectedMinor"),currency) } ?? "0"; loaded = true } catch { if current { failure = error.localizedDescription } }
    }
    private func save() async { guard current, loaded, !posting else { return }; guard let day = Int(anchor), let interval = Int(months), let ahead = Int(lead) else { failure = "锚点、间隔月数和提前天数须为整数。"; return }; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let name = name; let currency = currency; let type = type; let funding = funding; let target = target; let start = start; let until = until; let amount = amount; let revision = ScheduleUI.text(root,"revisionId"); let request = request; posting = true; defer { posting = false }
        do { let v = try await Task.detached { try service.store.inContext(expected: owner) { let minor = try AccountLedgerContract.parseBalance(amount,currency: currency); guard !minor.hasPrefix("-") else { throw AccountLedgerError.invalid("预计金额不能为负。") }; if let id { return try service.updateSchedule(bookID: book,id: id,name: name,fromAccountID: funding,toAccountID: target,start: start,until: until,anchor: day,months: interval,lead: ahead,expectedMinor: minor,expectedRevisionID: revision,requestID: request) }; return try service.createSchedule(bookID: book,name: name,currency: currency,type: type,fromAccountID: funding,toAccountID: target,start: start,until: until,anchor: day,months: interval,lead: ahead,expectedMinor: minor,requestID: request) } }.value; guard !Task.isCancelled, current else { return }; model.showSchedule(ScheduleUI.text(v,"id")) } catch { if current { failure = error.localizedDescription } }
    }
}
