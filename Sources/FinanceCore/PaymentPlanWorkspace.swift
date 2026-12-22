import SwiftUI
#if FINANCE_ISOLATED_TESTS && canImport(UserNotifications)
@preconcurrency import UserNotifications
#endif

struct PaymentPlanConfirmation: View {
    let model: FinanceViewModel
    let journal: Journal
    let schedule: PaymentSchedule
    var payment: ScheduledPayment? = nil
    var paymentDate = ""

    var body: some View {
        let plan = schedule.plan
        Section("核对付款计划") {
            Text(journal.accountLabel(plan.funding) + " → " + journal.accountLabel(plan.target))
            LabeledContent("每期", value: model.money(plan.minor))
            if let paid = payment, let id = paid.reversed {
                Text("冲销本期实付并恢复待付，仅更正账本，不会退回资金。")
                Text("原定 " + paid.original + " · 原流水 " + id)
                if let row = journal.ledger.transactions.first(where: { $0.id == id }) {
                    Text(row.business_date)
                    ForEach(row.entries, id: \.account) { line in
                        LabeledContent(journal.accountLabel(line.account), value: model.money(line.amount))
                    }
                }
            } else if let paid = payment {
                Text("新增实际流水并匹配本期，不会发起转账。")
                Text("原定 " + paid.original + " · 实付 " + paymentDate)
                if paid.interest != nil || paid.fee != nil {
                    let principal = plan.minor - (paid.interest?.amount ?? 0) - (paid.fee?.amount ?? 0)
                    LabeledContent("本金", value: model.money(principal))
                    if let item = paid.interest { LabeledContent("利息 · " + journal.accountLabel(item.account), value: model.money(item.amount)) }
                    if let item = paid.fee { LabeledContent("手续费 · " + journal.accountLabel(item.account), value: model.money(item.amount)) }
                }
                if paid.separate { Text("已选择另记一笔，请再次核对同日同额流水。") }
            } else { Text("只保存计划，不会自动扣款、发送通知或另记流水。") }
            ForEach(schedule.occurrences, id: \.id) { due in
                VStack(alignment: .leading) {
                    LabeledContent(due.due, value: due.skipped ? "已跳过" : due.unpaid ? "未付" : "已匹配")
                    if due.id.original != due.due { Text("原定 " + due.id.original) }
                    if let id = due.matched, let tx = journal.ledger.transactions.first(where: { $0.id == id }) {
                        Text(tx.business_date + " · " + (tx.note ?? "") + " · " + id)
                        if let merchant=tx.privateMerchant { LabeledContent("本机商户",value:merchant) }
                        if let head=journal.heads[id] { Text("版本 "+head) }
                    }
                }
            }
        }
    }
}

struct PaymentPlanWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    let device: String
    @State private var funding = ""
    @State private var target = ""
    @State private var recurringEnd = ""
    @State private var first = ""
    @State private var through = ""
    @State private var amount = ""

    #if FINANCE_ISOLATED_TESTS && canImport(UserNotifications)
    @State private var alertMessage=""
    @State private var scheduling=false

    @MainActor private func updateAlerts(enabled:Bool,pruneOnly:Bool=false) async {
        guard !scheduling,!model.hidden,!model.locked else { return }
        scheduling=true
        defer { scheduling=false }
        let revision=journal.history.count
        do {
            let batch=try await model.localReminderDates(revision:revision)
            let center=UNUserNotificationCenter.current()
            let existing=await center.pendingNotificationRequests()
            let owned=existing.map(\.identifier).filter { $0.hasPrefix(batch.prefix) }
            try Task.checkCancellation()
            guard try await model.localReminderDates(revision:revision)==batch else { throw FinanceError.stale }
            center.removePendingNotificationRequests(withIdentifiers:owned.filter { !enabled || batch.requests[$0]==nil })
            if pruneOnly { return }
            if !enabled { alertMessage="已撤销本账本待发提醒。";return }
            guard try await center.requestAuthorization(options:[.alert]) else {
                alertMessage="通知权限未开启，待付计划仍可在此查看。"
                return
            }
            var utc=Calendar(identifier:.gregorian)
            utc.timeZone=TimeZone(secondsFromGMT:0)!
            for (id,time) in batch.requests.sorted(by:{ $0.value == $1.value ? $0.key<$1.key:$0.value<$1.value }).prefix(64) {
                try Task.checkCancellation()
                guard try await model.localReminderDates(revision:revision)==batch else { throw FinanceError.stale }
                let body=UNMutableNotificationContent()
                body.title="康纳同学"
                body.body="有待查看的事项，请解锁后查看。"
                let parts=utc.dateComponents([.year,.month,.day,.hour,.minute,.timeZone],from:time)
                let trigger=UNCalendarNotificationTrigger(dateMatching:parts,repeats:false)
                try await center.add(UNNotificationRequest(identifier:id,content:body,trigger:trigger))
                do {
                    try Task.checkCancellation()
                    guard try await model.localReminderDates(revision:revision)==batch else { throw FinanceError.stale }
                } catch { center.removePendingNotificationRequests(withIdentifiers:[id]);throw error }
            }
            let pending=await center.pendingNotificationRequests()
            let ids=Set(pending.map(\.identifier))
            guard !model.hidden,!model.locked else { return }
            alertMessage="系统待发 \(batch.requests.keys.filter { ids.contains($0) }.count) / \(batch.requests.count) 项。未安排的事项请在此查看。"
        } catch { if !model.hidden && !model.locked { alertMessage="未能核实提醒状态，请在此查看到期事项。" } }
    }
    #endif

    private func accounts(_ kinds: [AccountKind]) -> [String] {
        journal.ledger.accounts.compactMap { id, kind in
            kinds.contains(kind) && !journal.archived.contains(id) ? id : nil
        }.sorted()
    }

    private func prepare(_ schedule: PaymentSchedule) throws {
        let revision = try journal.scheduleRevision(schedule)
        let command = Mutation(requestID: financeID(), bookID: journal.bookID,
                               currency: journal.ledger.currency, changes: [], schedule: revision)
        Task { await model.preparePlanning(command) }
    }

    private func create() {
        do {
            let plan = try MonthlyPlan(id: financeID(), version: "1", anchor: first, through: through,
                                       currency: journal.ledger.currency, minor: journal.ledger.currency.parse(amount),
                                       funding: funding, target: target, reminderDevice: device, leadDays: 0)
            try prepare(PaymentSchedule(plan))
        } catch { model.message = "请检查账户、日期和每期金额。" }
    }

    var body: some View {
        List {
            if let items=try? RecurringExpense.suggestions(in:journal),!items.isEmpty {
                Section("可能的周期支出") {
                    Text("核对前三期已有付款和后续日期后再确认。不会另记流水。")
                    TextField("计划截至 YYYY-MM-DD",text:$recurringEnd)
                    ForEach(items) { item in
                        Text(item.merchant+" · "+item.period+" · "+model.money(item.key.minor))
                        Text(journal.accountLabel(item.key.funding)+" → "+journal.accountLabel(item.key.category))
                        Button("预览计划 · 下期 "+item.next) {
                            do { try prepare(item.prepare(in:journal,through:recurringEnd,device:device)) }
                            catch { model.message="请核对原流水与截止日期，至少覆盖下一期。" }
                        }.frame(minHeight:48)
                    }
                }
            }
            #if FINANCE_ISOLATED_TESTS && canImport(UserNotifications)
            Section("本机提醒") {
                Text("仅安排未来的提醒，按账本时区上午 9 点发送通用提示，不显示财务明细。")
                Button("确认更新本机提醒") { Task { await updateAlerts(enabled:true) } }.frame(minHeight:48)
                Button("撤销本账本待发提醒") { Task { await updateAlerts(enabled:false) } }.frame(minHeight:48)
                if !alertMessage.isEmpty { Text(alertMessage) }
            }.disabled(scheduling).task(id:journal.history.count) { await updateAlerts(enabled:true,pruneOnly:true) }
            #endif
            Section("每月订阅或还款") {
                Picker("付款账户", selection: $funding) {
                    Text("请选择").tag("")
                    ForEach(accounts([.asset]), id: \.self) { id in Text(journal.accountLabel(id)).tag(id) }
                }.frame(minHeight: 48)
                Picker("费用或负债", selection: $target) {
                    Text("请选择").tag("")
                    ForEach(accounts([.expense,.liability]), id: \.self) { id in Text(journal.accountLabel(id)).tag(id) }
                }.frame(minHeight: 48)
                TextField("每期金额 · " + journal.ledger.currency.rawValue, text: $amount)
                TextField("首次到期 YYYY-MM-DD", text: $first)
                TextField("计划截至 YYYY-MM-DD", text: $through)
                Text("短月按月末到期，之后仍按首次到期的日号计算。")
                Button("预览新计划") { create() }.frame(minHeight: 48)
            }
            ForEach((journal.scheduleRequests ?? [:]).keys.sorted(), id: \.self) { id in
                if let review = try? journal.scheduleReview(id) {
                    let plan = review.schedule.plan
                    Section(journal.accountLabel(plan.funding) + " → " + journal.accountLabel(plan.target)) {
                        Text(plan.anchor + " 起 · 每期 " + model.money(plan.minor))
                        ForEach(review.schedule.occurrences, id: \.id) { due in
                            PaymentOccurrenceEditor(model: model, journal: journal, due: due,
                                                    review: review, prepare: prepare)
                        }
                    }
                } else { Text("此计划需要重新核对。") }
            }
        }.disabled(model.busy)
    }
}

private struct PaymentOccurrenceEditor: View {
    let model: FinanceViewModel
    let journal: Journal
    let due: PaymentSchedule.Due
    let review: ScheduleReview
    let prepare: (PaymentSchedule) throws -> Void
    @State private var actual = ""
    @State private var separate = false
    @State private var interest = ""
    @State private var fee = ""
    @State private var interestAccount = ""
    @State private var feeAccount = ""

    private func charges(_ title: String, amount: Binding<String>, account: Binding<String>) -> some View {
        Group {
            TextField("本期总额内的" + title + "（无则留空）", text: amount)
                .onChange(of: amount.wrappedValue) { _,_ in separate = false }
            Picker(title + "分类", selection: account) {
                Text("请选择").tag("")
                ForEach(journal.ledger.accounts.keys.sorted(), id: \.self) { id in
                    if journal.ledger.accounts[id] == .expense && !journal.archived.contains(id) {
                        Text(journal.accountLabel(id)).tag(id)
                    }
                }
            }.onChange(of: account.wrappedValue) { _,_ in separate = false }
        }
    }

    private func charge(_ value: String, _ code: String) throws -> Entry? {
        guard !value.isEmpty else { return nil }
        return try Entry(code, journal.ledger.currency.parse(value))
    }
    @State private var postponed = ""
    @State private var selected = ""

    private var candidates: [Posting] {
        let plan = review.schedule.plan
        return journal.ledger.transactions.filter { tx in
            tx.original_tx_id == nil && tx.entries.contains { $0.account == plan.funding && $0.amount == -plan.minor }
                && tx.entries.contains { $0.account == plan.target && $0.amount > 0 }
        }.sorted { ($0.business_date, $0.id) > ($1.business_date, $1.id) }
    }

    private func change(_ action: PaymentSchedule.Action) {
        do {
            var next = review.schedule
            try next.apply(action, original: due.id.original, in: journal)
            try prepare(next)
        } catch { model.message = "请核对延期日期和流水，已匹配的付款不能重复使用。" }
    }

    var body: some View {
        let status = review.stale.contains(due.id) ? "需复核" : due.skipped ? "已跳过" : due.unpaid ? "未付" : "已付"
        DisclosureGroup(due.due + " · " + status) {
            if due.due != due.id.original { Text("原定 " + due.id.original) }
            if due.unpaid {
                TextField("延期至 YYYY-MM-DD", text: $postponed)
                Button("预览延期") { change(.postpone(postponed)) }.frame(minHeight: 48)
                Button("预览跳过本期") { change(.skip) }.frame(minHeight: 48)
                TextField("实付日期 YYYY-MM-DD", text: $actual)
                    .onChange(of: actual) { _,_ in separate = false }
                if journal.ledger.accounts[review.schedule.plan.target] == .liability {
                    charges("利息", amount: $interest, account: $interestAccount)
                    charges("手续费", amount: $fee, account: $feeAccount)
                }
                Toggle("已核对同日同额记录，确为另一笔", isOn: $separate)
                Button("预览新增实付并匹配") {
                    do {
                        let command = try journal.paymentMutation(plan: review.schedule.plan.id, original: due.id.original,
                                                                  day: actual, separate: separate,
                                                                  interest: charge(interest,interestAccount), fee: charge(fee,feeAccount))
                        separate = false
                        Task { await model.preparePlanning(command) }
                    } catch FinanceError.duplicate { model.message = "有同日同额流水，请先核对是否可直接匹配。" }
                    catch { model.message = "请核对实付日期、账户及当前计划版本。" }
                }.frame(minHeight: 48)
                Picker("已付流水", selection: $selected) {
                    Text("请选择").tag("")
                    ForEach(candidates) { tx in
                        Text(tx.business_date + " · " + (tx.note ?? "") + " · " + tx.id).tag(tx.id)
                    }
                }.frame(minHeight: 48)
                Button("预览匹配") { change(.match(selected)) }.disabled(selected.isEmpty).frame(minHeight: 48)
            } else if let id = due.matched {
                Text("已匹配 " + id)
                if journal.reversiblePayment(plan: review.schedule.plan.id, original: due.id.original) != nil {
                    Button("预览冲销本期录入的实付") {
                        do {
                            let command = try journal.reversePayment(plan: review.schedule.plan.id, original: due.id.original)
                            Task { await model.preparePlanning(command) }
                        } catch { model.message = "付款或关联记录已变更，请重新核对。" }
                    }.frame(minHeight: 48)
                }
                Button("预览解除匹配") { change(.unmatch) }.frame(minHeight: 48)
            }
        }.buttonStyle(.borderless)
    }
}
