#if canImport(SwiftUI) && canImport(Security)
import Foundation
import SwiftUI
#if FINANCE_ISOLATED_TESTS && canImport(UserNotifications)
@preconcurrency import UserNotifications
#endif

@MainActor
@Observable
final class FinanceViewModel {
    fileprivate let service: FinanceService
    private(set) var journal: Journal?
    private(set) var statement: Statement?
    private(set) var preview: FinanceService.Preview?
    private(set) var busy = false
    private(set) var locked = false
    private(set) var walletSelection: WalletSelection?
    private(set) var walletProgress: WalletPreflight.Progress?
    private(set) var walletPaused: WalletPreflight.Progress?
    private(set) var walletReview: WalletReview?
    private(set) var withdrawalReview: WithdrawalReview?
    private(set) var walletEnabled = false
    var form = Booking()
    var draftText: LocalDraft?
    private(set) var localDraftVersion: String?
    var message = ""
    var hidden = false
    var search = ""

    init(service: FinanceService) { self.service = service }

    func refresh() async {
        do {
            let loaded = try await service.snapshot()
            let report = try await service.report()
            let enabled = await service.canImportWallet()
            guard !locked else { return }
            journal = loaded
            walletEnabled = enabled
            statement = report
            #if FINANCE_ISOLATED_TESTS && canImport(UserNotifications)
            // Every successful refresh observes incoming/local plan edits, not
            // only visits to the plans screen. Revocation never creates alerts.
            let revision=loaded.history.count
            if let batch=try? await service.localReminderDates(revision:revision),!locked,!hidden {
                let center=UNUserNotificationCenter.current()
                let pending=await center.pendingNotificationRequests()
                if !locked,!hidden,journal?.history.count==revision {
                    center.removePendingNotificationRequests(withIdentifiers:pending.map(\.identifier).filter {
                        $0.hasPrefix(batch.prefix) && batch.requests[$0]==nil
                    })
                }
            }
            #endif
        } catch { lock() }
    }

    func lock() {
        guard !locked else { return }
        #if FINANCE_ISOLATED_TESTS
        syncScheduler?.stop()
        syncScheduler = nil
        syncPipeline = nil
        sourceInputs = nil
        entityAccess = nil
        inboxAccess?.revoke()
        inboxAccess = nil
        noticeTransport = nil
        deliveryTransport = nil
        recoveryBranches = nil
        #endif
        service.session.revoke()
        locked = true
        busy = false
        hidden = true
        walletSelection = nil
        walletReview = nil
        withdrawalReview = nil
        walletEnabled = false
        walletProgress = nil
        walletPaused = nil
        journal = nil
        statement = nil
        preview = nil
        form = Booking()
        localDraftVersion = nil
        draftText = nil
        search = ""
        message = ""
        Task { await service.lock() }
    }

    func loadDraft() async { await actOnDraft(.load) }

    func saveDraft() async {
        guard !busy, !locked, !hidden, form.correction == nil else { return }
        do {
            let value = try draftText ?? LocalDraft.capture(form)
            await actOnDraft(.save(value, expected: localDraftVersion))
        } catch { message = "请检查拆分行，再保存本机草稿。" }
    }

    func discardDraft(_ version: String) async {
        guard version == localDraftVersion else { return }
        await actOnDraft(.discard(expected: version))
    }

    private func actOnDraft(_ action: LocalDraft.Action) async {
        guard let journal, !busy, !locked, !hidden, preview == nil, form.correction == nil else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.localDraft(action, book: journal.bookID)
            guard !locked, !hidden else { return }
            localDraftVersion = result?.version
            switch action {
            case .load:
                draftText = result?.form
                message = result == nil ? "没有本机草稿。" : "回填会替换当前新增表单。请先核对是否已入账。"
            case .save:
                message = "已保存本机草稿，尚未入账。"
            case .discard:
                draftText = nil
                message = "已放弃本机草稿。"
            }
        } catch {
            if !locked { message = "草稿可能已变化或无法解锁，请重新读取后核对。" }
        }
    }

    func fillDraft() {
        guard !busy, !locked, !hidden, preview == nil, form.correction == nil, let draftText else { return }
        do {
            form = try draftText.booking()
            self.draftText = nil
            message = "请核对资金账户与拆分行，再重新预览。"
        } catch { message = "请核对类型与拆分行，使用半角逗号分隔各行。" }
    }

    func reviewRule(_ match:PostingSearch.Match) async {
        guard let journal,!busy,!hidden,!locked else { return }
        busy=true
        defer { busy=false }
        message=""
        preview=nil
        do {
            let next=try await service.prepareRuleReview(match,revision:journal.history.count)
            guard !locked,!hidden else { await service.cancel(); return }
            preview=next
        } catch {
            if !locked && !hidden { message="没有可应用的分类变化，或此流水含关联记录。请刷新后核对。" }
        }
    }

    func prepare(reversing match: PostingSearch.Match? = nil, check: Reconciliation? = nil, adjusting: Bool = false, refund:(() throws -> Mutation)? = nil) async {
        guard let journal, !busy, !hidden, !locked else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let command: Mutation
            if let refund {
                command=try refund()
            } else if let check, adjusting {
                command = try check.adjustment(in: journal)
            } else if let check {
                command = Mutation(requestID: financeID(), bookID: journal.bookID,
                                   currency: journal.ledger.currency, changes: [], reconciliation: check)
            } else if let match {
                command = try match.reversal(in: journal)
            } else {
                command = try form.command(in: journal)
            }
            let next = try await service.prepare(command)
            guard !locked, !hidden else { await service.cancel(); return }
            preview = next
        } catch {
            if !locked { message = "请核对日期、金额、账户和关联退款后重试。" }
        }
    }

    func reviewOriginal(_ id: String, transaction: String, attaching: Bool, expected: String? = nil,revision:Int?=nil) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let draft = try await service.prepareOriginalLink(id, transaction: transaction, attaching: attaching, expected: expected,revision:revision)
            guard !hidden, !locked else { await service.cancel(); return }
            preview = draft
        } catch {
            if !locked { message = "请检查原件完整性、流水版本和写入权限。" }
        }
    }

    func prepareAccount(_ revision: AccountRevision, book: String) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let draft = try await service.prepareAccount(revision, book: book)
            guard !locked, !hidden else { await service.cancel(); return }
            preview = draft
        } catch FinanceError.stale {
            if !locked { message = "账本已变更，请重新打开后核对。" }
        } catch {
            if !locked { message = "请检查账户名称、尾号、日期、期初权益科目及余额范围。" }
        }
    }

    func preparePreferences(_ value: BookPreferences, parent: String?, book: String) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let draft = try await service.preparePreferences(value, parent: parent, book: book)
            guard !locked, !hidden else { await service.cancel(); return }
            preview = draft
        } catch {
            if !locked { message = "请核对商户、账户、分类、优先级及设置版本。" }
        }
    }

    func reviewWithdrawal(_ batch: String, revision: Int) async {
        guard !busy, !locked, !hidden, walletEnabled, walletSelection == nil else { return }
        busy = true
        defer { busy = false }
        message = ""
        withdrawalReview = nil
        do {
            let (review, approval) = try await service.reviewWithdrawal(batch, revision: revision)
            guard !locked, !hidden else { await service.cancel(); return }
            if let approval { preview = approval } else { withdrawalReview = review }
        } catch {
            if !locked { message = "无法确认批次来源或版本，请重新核对。" }
        }
    }

    func transferDocuments() async -> [String] {
        guard !busy,!locked,!hidden,walletEnabled else { return [] }
        let originals=(try? await service.originalIDs()) ?? []
        guard !locked,!hidden,walletEnabled else { return [] }
        return originals.sorted()
    }

    func reviewTransfer(outgoing:String="",from:String="",left:String="",incoming:String="",to:String="",right:String="",undo:String?=nil) async {
        guard !busy,!locked,!hidden,walletEnabled,let journal else { return }
        busy=true
        defer { busy=false }
        message=""
        do {
            let command:Mutation
            if let undo {
                guard let pair=journal.activeBankPairs[undo] else { throw FinanceError.stale }
                command=try journal.transferCommand(pair,request:financeID(),undo:undo)
            } else {
                command=try await service.bankTransfer(outgoing,from:from,left:left,incoming:incoming,to:to,right:right)
            }
            let draft=try await service.prepare(command)
            guard !locked,!hidden,walletEnabled else { await service.cancel();return }
            preview=draft
        } catch {
            if !locked { message="请核对两份原件的方向、日期、金额和账户，确认流水尚未被使用。" }
        }
    }

    func reviewBank(_ bank: String) async {
        guard !busy, !locked, !hidden, walletEnabled, let journal else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let command = try journal.bankDecision(bank)
            let draft = try await service.prepare(command)
            guard !locked, !hidden else { await service.cancel(); return }
            preview = draft
        } catch {
            if !locked { message = "请核对订单、日期、账户、金额，以及是否已有其他关联。" }
        }
    }

    func prepareBudget(_ plan: BudgetPlan, parent: String?, revision: Int) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        do {
            let draft = try await service.prepareBudgetPlan(plan, expectedParent: parent, ledgerRevision: revision)
            guard !hidden, !locked else { await service.cancel(); return }
            message = ""
            preview = draft
        } catch {
            if !locked { message = "请检查预算是否重叠、金额范围、账本版本和保存权限。" }
        }
    }

    func prepareWatch(_ snapshot: WatchSnapshot, parent: String?) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        do {
            let draft = try await service.prepareWatch(snapshot, expectedHead: parent)
            guard !hidden, !locked else { await service.cancel(); return }
            message = ""
            preview = draft
        } catch {
            if !locked { message = "请核对标的、报价日期、当前版本和保存权限。" }
        }
    }

    func preparePlanning(_ command: Mutation) async {
        guard !busy, !locked, !hidden, preview == nil, command.savings != nil || command.schedule != nil || command.claims != nil || command.investment != nil else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.prepare(command)
            guard !hidden, !locked else { await service.cancel(); return }
            message = ""
            preview = result
        } catch {
            if !locked { message = "请重新核对金额、分配和当前版本。" }
        }
    }

    func prepareScenario(_ scenario: CashScenario, parent: String?) async {
        guard !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.prepareScenario(scenario, expectedHead: parent)
            guard !hidden, !locked else { await service.cancel(); return }
            message = ""
            preview = result
        } catch {
            if !locked { message = "请核对情景内容、当前版本和保存权限。" }
        }
    }

    func prepareReport(_ inputs: MonthReport.Inputs) async {
        guard !busy, !locked, !hidden else { return }
        message = ""
        busy = true
        defer { busy = false }
        do {
            let result = try await service.prepareMonthReport(inputs)
            if !locked { preview = result }
        } catch {
            if !locked { message = "请核对月份、账本和报价日期。" }
        }
    }

    func pickWallet(_ url: URL) async {
        guard !busy, !locked, !hidden, walletEnabled else { return }
        busy = true
        defer { busy = false }
        message = ""
        walletReview = nil
        walletSelection = nil
        do {
            let selection = try await service.pickWallet(url)
            guard !locked, !hidden else { await service.cancel(); return }
            walletSelection = selection
        } catch {
            if !locked { message = "无法读取，请选择不超过 16 MiB 的微信或支付宝账单（UTF-8 CSV 或单表 XLSX），或合成银行模板（UTF-8 CSV）。" }
        }
    }

    #if FINANCE_ISOLATED_TESTS
    func localReminderDates(revision:Int) async throws -> LocalReminderDates {
        guard !hidden,!locked else { throw FinanceError.locked }
        let dates=try await service.localReminderDates(revision:revision)
        guard !hidden,!locked,journal?.history.count==revision else { throw FinanceError.stale }
        return dates
    }
    var recoveryBranches: WritableBranches?
    var entityAccess: ImportSendAccess?
    var serviceForIsolatedHost:FinanceService {service}
    var syncPipeline:FinanceSyncScheduler.Pipeline?
    var syncScheduler:FinanceSyncScheduler?
    func enableScheduledSync(_ enabled:Bool) {
        syncScheduler?.stop();syncScheduler=nil
        guard enabled,!locked,!hidden,let pipeline=syncPipeline,pipeline.authorized() else{return}
        let scheduler=FinanceSyncScheduler(pipeline)
        syncScheduler=scheduler
        scheduler.observeNetwork()
        scheduler.signal(.foreground)
    }
    var inboxAccess:SyntheticInboxAccess?
    var noticeTransport: SyntheticFinancePull?
    var deliveryTransport: SyntheticFinancePull?
    var sourceInputs: (@Sendable () throws -> ImportSourceReview.Inputs)?
    func selectSyntheticWallet(_ bytes: Data) async throws {
        guard walletEnabled, !busy, !locked, !hidden, walletProgress == nil else { throw FinanceError.denied }
        let selected = try await service.syntheticWallet(bytes)
        guard !locked, !hidden else { throw FinanceError.locked }
        walletSelection = selected
    }
    #endif

    func findPausedWallet() async {
        guard walletEnabled, !locked, !hidden, walletProgress == nil else { return }
        do {
            let value = try await service.pausedWallet()
            if !locked, !hidden, walletProgress == nil, !busy { walletPaused = value }
        } catch {
            if !locked { message = "无法验证本机预检进度，请检查账本权限与文件完整性。" }
        }
    }

    func beginPreflight(_ mapping: WalletMapping) async {
        guard let selected = walletSelection, walletProgress == nil, !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.beginWalletCheck(id: selected.id, mapping: mapping)
            guard !locked, !hidden, walletSelection?.id == selected.id else {
                try? await service.pauseWalletCheck(result.id)
                return
            }
            message = ""
            walletProgress = result
            walletPaused = nil
        } catch {
            if !locked { message = "请核对原文件、来源和账户映射。其他账单格式可使用普通预览。" }
        }
    }

    func advancePreflight(_ id: String) async {
        do {
            while let page = walletProgress, page.id == id, !page.complete, !locked, !hidden {
                try Task.checkCancellation()
                let next = try await service.checkWalletPage(page)
                guard walletProgress == page, !locked else { return }
                walletProgress = next
            }
        } catch {
            if walletProgress?.id == id, !locked { await stopPreflight(id, discard: false) }
        }
    }

    func stopPreflight(_ id: String, discard: Bool) async {
        guard !busy, !locked, walletProgress?.id == id || walletPaused?.id == id else { return }
        busy = true
        defer { busy = false }
        walletProgress = nil
        walletSelection = nil
        walletPaused = nil
        do {
            if discard { try await service.cancelWalletCheck(id) }
            else { try await service.pauseWalletCheck(id) }
            await service.cancel()
            let saved = try await service.pausedWallet()
            if !locked {
                walletPaused = saved
                message = discard ? "已取消预检。" : "预检已暂停，请重新选择相同账单并核对来源和账户。"
            }
        } catch {
            await service.cancel()
            if !locked { message = "进度可能已变化，请重新打开导入页面核对。" }
        }
    }

    func finishPreflight() async {
        guard let progress = walletProgress, progress.complete, !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await service.finishWalletCheck(progress)
            guard !locked, !hidden else { await service.cancel(); return }
            walletProgress = nil
            walletSelection = nil
            walletReview = result
            preview = result.approval
        } catch {
            walletProgress = nil
            walletSelection = nil
            await service.cancel()
            if !locked { message = "完整预览未完成，请重新选择账单核对。" }
        }
    }

    func reviewStatus(_ item:PaymentStatus) async {
        guard !busy,!locked,!hidden,walletReview?.rows.incomplete.contains(item)==true else { return }
        busy=true
        defer { busy=false }
        walletReview=nil
        preview=nil
        do {
            let next=try await service.reviewPaymentStatus(item)
            guard !locked,!hidden else { await service.cancel();return }
            message=""
            preview=next
        } catch {
            if !locked { message="状态已变化，请重新预览文件。" }
        }
    }

    func reviewDeposit(_ item:StatementCSV.RefundCandidate,asset:String,liability:String) async {
        guard !busy,!hidden,!locked,walletReview?.rows.refunds.contains(where:{ $0.key==item.key })==true else { return }
        busy=true
        defer { busy=false }
        walletReview=nil
        preview=nil
        do {
            let next=try await service.reviewWalletRefund(item.key,asset:asset,liability:liability)
            guard !hidden,!locked else { await service.cancel();return }
            message="只确认第 \(item.line) 行退款到账，负债将专用于暂记。其余明细需重新预览。"
            preview=next
        } catch {
            if !locked { message="请核对实际到账账户及零期初专用负债，再重新预览。" }
        }
    }

    func review(_ mapping: WalletMapping) async {
        guard let selection = walletSelection, !busy, !locked, !hidden else { return }
        busy = true
        defer { busy = false }
        message = ""
        do {
            let result = try await service.reviewWallet(id: selection.id, mapping: mapping)
            guard !locked, !hidden else { await service.cancel(); return }
            walletReview = result
            walletSelection = nil
            preview = result.approval
        } catch {
            if !locked { message = "请核对来源标识、科目和账单格式。" }
        }
    }

    func cancel() async {
        withdrawalReview = nil
        walletSelection = nil
        walletReview = nil
        preview = nil
        await service.cancel()
    }

    func confirm(rechecked:Bool=false) async {
        guard !busy, !locked, !hidden, let preview else { return }
        busy = true
        defer { busy = false }
        do {
            let receipt = try await service.confirmFromNativeView(preview,rechecked:rechecked)
            await refresh()
            if !locked {
                form = Booking()
                draftText = nil
                message = preview.command.walletImport == nil ? "已保存在本机。" : "已导入本机，回执 " + receipt
                if localDraftVersion != nil { message += " 本机草稿仍保留，请核对流水，避免重复入账。" }
            }
        } catch {
            if !locked { message = "未确认入账，请重新预览。" }
        }
        walletReview = nil
        withdrawalReview = nil
        self.preview = nil
    }

    func money(_ minor: Int64?) -> String {
        guard !hidden else { return "金额已隐藏" }
        guard let minor, let currency = journal?.ledger.currency else { return "期初未知" }
        return currency.rawValue + " " + currency.display(minor)
    }
}

// Internal candidate only. The app must not link an entry until all release gates pass.
private struct RefundHoldPanel: View {
    let journal:Journal
    let model:FinanceViewModel
    @State private var day=""
    @State private var asset=""
    @State private var liability=""
    @State private var amount=""
    @State private var receipt=""
    @State private var purchase=""
    @State private var expense=""

    private func accounts(_ kind:AccountKind) -> [String] {
        journal.ledger.accounts.filter { $0.value==kind && !journal.archived.contains($0.key) }.keys.sorted()
    }

    var body:some View {
        DisclosureGroup("未匹配退款 · 待找原单 "+String(journal.unclaimedRefunds.count)) {
            Text("仅本机。实际到账后增加资金和待认领负债，不记收入。暂记负债首次使用须期初为零且无流水，此后专用于退款。")
            TextField("到账日期 YYYY-MM-DD",text:$day)
            TextField("到账金额 · "+journal.ledger.currency.rawValue,text:$amount)
            Picker("到账资产",selection:$asset) {
                Text("请选择").tag("")
                ForEach(accounts(.asset),id:\.self) { Text(journal.accountLabel($0)).tag($0) }
            }
            Picker("退款暂记负债",selection:$liability) {
                Text("请选择").tag("")
                ForEach(accounts(.liability),id:\.self) { Text(journal.accountLabel($0)).tag($0) }
            }
            Button("预览退款到账") {
                Task { await model.prepare(refund:{ try journal.depositRefund(day,asset:asset,liability:liability,amount:amount) }) }
            }.frame(minHeight:48)
            if !journal.unclaimedRefunds.isEmpty {
                Picker("待认领到账",selection:$receipt) {
                    Text("请选择").tag("")
                    ForEach(journal.unclaimedRefunds) { row in
                        Text(row.business_date+" · "+model.money(row.entries.first?.amount)+" · "+row.id).tag(row.id)
                    }
                }
                TextField("原消费流水编号",text:$purchase)
                Picker("原费用分类",selection:$expense) {
                    Text("请选择").tag("")
                    ForEach(accounts(.expense),id:\.self) { Text(journal.accountLabel($0)).tag($0) }
                }
                Text("按到账日整笔冲减原费用，不再增加资金。确认后锁定已关联的版本。")
                Button("预览认领") {
                    Task { await model.prepare(refund:{ try journal.matchRefund(receipt,purchase:purchase,expense:expense) }) }
                }.frame(minHeight:48)
            }
        }
    }
}

struct FinanceWorkspace: View {
    private enum Page: String, CaseIterable, Identifiable {
        case summary = "总览", transactions = "流水", accounts = "账户", new = "记一笔", wallet = "账单导入", originals = "凭证原件", reports = "月报", backup = "备份与恢复"
        case planning = "储蓄与现金预测"
        case investments = "持仓与成交"
        case claims = "垫付与报销"
        case payments = "付款计划"
        case scenarios = "手工现金情景"
        case watch = "自选与投资笔记"
        case budgets = "月度预算"
        case trends = "收支趋势"
        case preferences = "账本规则与偏好"
        #if FINANCE_ISOLATED_TESTS
        case writable = "可写恢复演练"
        case entities = "多实体争议复核"
        case review = "同源争议复核"
        #endif
        case sync = "同步中心"
        case portable = "隔离恢复"
        var id: String { rawValue }
    }

    @Environment(\.scenePhase) private var phase
    @State private var model: FinanceViewModel
    @State private var page: Page? = .summary

    let selectedMail: FinanceSelectedMail?

    init(service: FinanceService, selectedMail: FinanceSelectedMail? = nil) {
        self.selectedMail = selectedMail
        _model = State(initialValue: FinanceViewModel(service: service))
    }

    init(model: FinanceViewModel, selectedMail: FinanceSelectedMail?) {
        _model = State(initialValue: model)
        self.selectedMail = selectedMail
    }

    var body: some View {
        Group {
            if model.locked || phase != .active {
                ContentUnavailableView("财务已锁定", systemImage: "lock.fill")
            } else if let j = model.journal, let report = model.statement {
                NavigationSplitView {
                    List(Page.allCases, selection: $page) { p in
                        #if FINANCE_ISOLATED_TESTS
                        if (p != .review || model.sourceInputs != nil) && (p != .entities || model.entityAccess != nil) && (p != .writable || model.recoveryBranches != nil) {
                            NavigationLink(value: p) { Text(p.rawValue).frame(minHeight: 48) }
                        }
                        #else
                        NavigationLink(value: p) { Text(p.rawValue).frame(minHeight: 48) }
                        #endif
                    }
                    .navigationTitle("财务")
                } detail: {
                    VStack {
                        if !model.message.isEmpty { Text(model.message).padding() }
                        if let result = model.walletReview {
                            WalletReviewView(model: model, review: result)
                        } else if let preview = model.preview {
                            confirmation(preview, journal: j)
                        } else {
                            switch page ?? .summary {
                            case .summary: overview(report)
                            case .accounts: accounts(j, report)
                            case .transactions: PostingSearchWorkspace(model: model, journal: j) { page = .new }
                            case .new: editor(j)
                            case .originals: OriginalLibrary(service: model.service, hidden: model.hidden, model: model, journal: j, mail: selectedMail)
                            case .wallet: WalletImportView(model: model, journal: j)
                            case .reports: ReportsView(model: model, journal: j, service: model.service)
                            case .investments:
                                if model.hidden { Text("显示金额后可核对持仓。") }
                                else { InvestmentWorkspace(model: model, journal: j, service: model.service).id(j.history.count) }
                            case .claims:
                                if model.hidden { Text("显示金额后可核对报销。") }
                                else { ClaimWorkspace(model: model, service: model.service, journal: j) }
                            case .payments:
                                if model.hidden { Text("显示金额后可查看付款计划。") }
                                else { PaymentPlanWorkspace(model: model, journal: j, device: model.service.session.scope.device) }
                            case .planning:
                                if model.hidden { Text("显示金额后可查看储蓄与现金预测。") }
                                else {
                                    VerifiedPlanningView(model: model, journal: j, service: model.service)
                                        .id(j.history.count)
                                }
                            case .scenarios: CashScenarioView(model: model, journal: j)
                            case .watch: WatchWorkspace(model: model, journal: j)
                            case .budgets: BudgetWorkspace(model: model, journal: j)
                            case .trends: TrendWorkspace(model: model, journal: j)
                            case .preferences: PreferenceWorkspace(model: model, journal: j)
                            #if FINANCE_ISOLATED_TESTS
                            case .writable:
                                if !model.hidden, let branches = model.recoveryBranches {
                                    WritableBranchPage(service: model.service, branches: branches, access: model.entityAccess)
                                } else { Text("显示金额并解锁后可核对可写分支。") }
                            case .entities:
                                if !model.hidden, let access = model.entityAccess {
                                    EntityReviewPage(inbox:model.inboxAccess,transport:model.noticeTransport, delivery:model.deliveryTransport, service: model.service, access: access)
                                } else { Text("显示金额并授权后可核对多实体争议。") }
                            case .review:
                                if model.hidden { Text("显示金额后可核对同源记录。") }
                                else { SourceReviewPage(model: model, service: model.service) }
                            #endif
                            case .sync:
                                if model.hidden { Text("显示金额后可查看同步进度。") }
                                else { SyncCenter(service: model.service, book: j.bookID, model:model) }
                            case .backup:
                                #if FINANCE_ISOLATED_TESTS
                                BackupView(service: model.service, hidden: model.hidden, entityAccess: model.entityAccess)
                                #else
                                BackupView(service: model.service, hidden: model.hidden)
                                #endif
                            case .portable: PortableWorkspace(service: model.service, hidden: model.hidden)
                            }
                        }
                    }
                    .disabled(model.busy)
                    .navigationTitle(page?.rawValue ?? "财务")
                    .toolbar {
                        Button(model.hidden ? "显示金额" : "隐藏金额") { model.hidden.toggle() }
                            .disabled(model.preview != nil || model.walletReview != nil || model.walletSelection != nil || page == .new)
                        Button("锁定") { model.lock() }
                    }
                }
            } else {
                ProgressView("正在读取账本")
            }
        }
        .privacySensitive()
        .task { await model.refresh() }
        #if FINANCE_ISOLATED_TESTS
        .task { model.syncScheduler?.signal(.foreground) }
        #endif
        .onChange(of: phase) { _, next in if next != .active { model.lock() } }
        .onDisappear { model.lock() }
    }

    private func overview(_ s: Statement) -> some View {
        List {
            Section("本机账本 · 所有已入账记录") {
                LabeledContent("账面净资产", value: model.money(s.netAssets))
                if !s.missingOpenings.isEmpty {
                    LabeledContent("已知账户小计", value: model.money(s.knownAssets))
                    Text("期初未知：" + s.missingOpenings.sorted().joined(separator: "、"))
                }
                LabeledContent("收入", value: model.money(s.income))
                LabeledContent("净消费", value: model.money(s.expense))
                LabeledContent("收支结余", value: model.money(s.surplus))
                LabeledContent("现金流", value: model.money(s.cashFlow))
            }
            Section("分类净消费") {
                ForEach(s.categories.keys.sorted(), id: \.self) { category in
                    LabeledContent(category, value: model.money(s.categories[category]))
                }
            }
        }
    }

    private func accounts(_ j: Journal, _ s: Statement) -> some View {
        List {
            if !model.hidden {
                NavigationLink("新建账户") { AccountProfileView(model: model, journal: j) }.frame(minHeight: 48)
            }
            ForEach([AccountKind.asset, .liability], id: \.self) { kind in
                Section(kind == .asset ? "资产" : "负债 · 欠款") {
                    ForEach(j.ledger.accounts.filter { $0.value == kind }.keys.sorted(), id: \.self) { id in
                        NavigationLink {
                            AccountComparisonView(journal: j, account: id, hidden: model.hidden) { check, adjusting in
                                Task { await model.prepare(check: check, adjusting: adjusting) }
                            }
                        } label: {
                            let value = j.unknown.contains(id) ? nil : s.balances[id].map { kind == .asset ? $0 : -$0 }
                            VStack(alignment: .leading) {
                                LabeledContent(j.accountLabel(id) + (j.archived.contains(id) ? " · 已归档" : ""), value: model.money(value))
                                if !model.hidden, let last = j.history.values.compactMap({ $0.command.reconciliation })
                                    .filter({ $0.account == id }).max(by: { ($0.through, $0.matches(j) ? 1 : 0) < ($1.through, $1.matches(j) ? 1 : 0) }) {
                                    Text(last.through + (last.matches(j) ? " 已核对" : " 需重新核对")).font(.caption)
                                }
                            }.frame(minHeight: 48)
                        }
                        if let current = j.accountProfile(id), !model.hidden {
                            NavigationLink("编辑 " + current.profile.label) {
                                AccountProfileView(model: model, journal: j, current: current)
                            }.frame(minHeight: 48)
                        }
                    }
                }
            }
        }
    }

    private func editor(_ j: Journal) -> some View {
        @Bindable var vm = model
        let available = j.ledger.accounts.filter { !j.archived.contains($0.key) }
        return Form {
            if let edit = model.form.correction {
                Text("更正流水 " + edit.id)
                if let source = edit.posting.strong_key { Text("保留来源 " + source) }
                Button("放弃更正，新增流水") { model.form = Booking() }.frame(minHeight: 48)
            } else {
                LocalDraftPanel(model: model)
                RefundHoldPanel(journal:j,model:model).id(j.history.count)
            }
            if model.draftText == nil || model.form.correction != nil {
                Picker("类型", selection: Binding(get: { model.form.kind }, set: { kind in
                    guard kind != model.form.kind else { return }
                    model.form.kind = kind
                    model.form.original = ""
                    model.form.counterparty = ""
                    model.form.extra = []
                })) {
                    ForEach(Booking.Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                TextField((model.form.kind == .transfer || model.form.kind == .repayment ? "本金" : "首行金额") + " · " + j.ledger.currency.rawValue, text: $vm.form.amount)
                TextField("日期 YYYY-MM-DD", text: $vm.form.date)
                Picker("账户", selection: $vm.form.account) {
                    Text("请选择").tag("")
                    ForEach(available.filter { model.form.accepts($0.value, primary: true) }.keys.sorted(), id: \.self) {
                        Text(j.accountLabel($0)).tag($0)
                    }
                }
                if model.form.kind == .expense, model.form.correction == nil {
                    TextField("商户（仅用于本账本分类建议）", text: $vm.form.merchant)
                    if let id=j.preferences.suggestedTag,let tag=j.preferences.labels?.items.first(where:{ $0.id==id && !$0.archived }) {
                        Text("建议标签 "+tag.name+"，请在下方自行勾选。")
                    }
                    if let suggestion = j.preferences.suggestion(for: model.form, in: j) {
                        Button("采用建议分类 · " + suggestion) {
                            model.form.counterparty = suggestion
                        }.frame(minHeight: 48)
                    }
                }
                Picker("分类或对方账户", selection: $vm.form.counterparty) {
                    Text("请选择").tag("")
                    ForEach(available.filter { model.form.accepts($0.value, primary: false) }.keys.sorted(), id: \.self) {
                        Text(j.accountLabel($0)).tag($0)
                    }
                }
                BookingLines(model: model, available: available)
                if model.form.kind == .refund {
                    Picker("原消费", selection: $vm.form.original) {
                        Text("请选择").tag("")
                        ForEach(j.ledger.transactions.filter { t in
                            t.id != model.form.correction?.id && t.original_tx_id == nil &&
                            t.entries.contains { $0.account == model.form.counterparty && $0.amount > 0 }
                        }) { t in
                            Text(t.business_date + " · " + (t.note ?? t.id)).tag(t.id)
                        }
                    }
                }
                if model.form.correction == nil, let labels=j.preferences.labels {
                    DisclosureGroup("本机标签 · 已选 "+String(model.form.labelIDs.count)) {
                        ForEach(labels.items.filter { !$0.archived }) { label in
                            Toggle(label.name,isOn:Binding(get:{ model.form.labelIDs.contains(label.id) },set:{ enabled in
                                model.form.labelIDs.removeAll { $0 == label.id }
                                if enabled { model.form.labelIDs.append(label.id) }
                            })).frame(minHeight:48)
                        }
                    }
                }
                TextField("保存本机商户（可选）", text: $vm.form.privateMerchant)
                TextField("备注", text: $vm.form.note)
                TextField("本机支付渠道（可选，不改变账户）",text:$vm.form.paymentChannel)
                Text("本机商户、支付渠道及标签保留在加密账本及完整备份中，普通发送不含这些字段。").font(.footnote)
                Button("预览影响") { Task { await model.prepare() } }
                    .buttonStyle(.borderedProminent).frame(minHeight: 48)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.hidden = false }
    }

    private func confirmation(_ p: FinanceService.Preview, journal: Journal) -> some View {
        List {
            if let detail=p.ruleReview {
                Section("只更正这笔已保存支出的分类") { Text(verbatim:detail) }
            }
            if let state=p.command.paymentStatus {
                Section("仅保存付款状态，不入账") {
                    Text("第 \(state.line) 行 · \(state.state) · \(state.day) · "+model.money(state.amount))
                    Text("保存在本机加密账本和备份。其他明细请重新预览。")
                    Button("确认保存状态") { Task { await model.confirm() } }.frame(minHeight:48)
                }
            } else if let account = p.command.account {
                let profile = account.profile
                Section(account.parent == nil ? "确认新建账户" : "确认修改账户") {
                    Text(profile.label)
                    if profile.kind == .liability {
                        if let old=journal.accountProfile(profile.id) { Text("原设置 · "+old.profile.cardDetails) }
                        Text("本次 · "+profile.cardDetails)
                    }
                    Text(profile.kind == .asset ? "资产" : "负债 · 正数为欠款")
                    LabeledContent("启用日期", value: profile.day)
                    LabeledContent("期初余额", value: model.money(profile.balance.flatMap(Int64.init)))
                    Text(profile.liquid ? "计入流动资金" : "不计入流动资金")
                    Text(account.archived ? "归档并保留历史" : "启用账户")
                    LabeledContent("已知净值", value: model.money(p.before.knownAssets) + " → " + model.money(p.after.knownAssets))
                    if !p.command.changes.isEmpty { Text("同时记入期初权益，不计入当期收支。") }
                }
            } else if let preferences = p.command.preferences {
                Section("核对本账本的全部设置") {
                    Text("确认后保存为新版本，未列出的旧规则将停用。不会更改历史流水。")
                    PreferenceDetails(value: preferences.snapshot)
                }
            } else if let withdrawal = p.command.withdrawal {
                Section("撤回本机导入批次") {
                    Text(withdrawal.batch)
                    Text("仅处理下列项目。已撤销的项目跳过，旧操作记录保留。")
                    LabeledContent("净消费", value: model.money(p.before.expense) + " → " + model.money(p.after.expense))
                }
                Section("拟撤销流水 · \(p.command.changes.count) 笔") {
                    ForEach(p.command.changes, id: \.txID) { change in Text(change.txID) }
                }
                Section("仅解绑银行来源 · \(p.command.bankEvidence?.count ?? 0) 条") {
                    ForEach(p.command.bankEvidence ?? [], id: \.bank) { row in
                        Text(row.day + " · 第 \(row.line) 行 · " + model.money(row.amount))
                        Text("银行凭据 " + row.bank)
                        Text("保留流水 " + (journal.bankRecords[row.bank]?.target ?? ""))
                    }
                }
                Section("待人工复核，保留不动 · \(withdrawal.review.count) 项") {
                    ForEach(withdrawal.review, id: \.self) { id in Text(id) }
                }
            } else if let pair=p.command.bankPair {
                Section(p.command.changes.first?.replacement == nil ? "撤回内部转账" : "内部转账") {
                    Text(pair.debit.day + " · " + model.money(pair.debit.amount))
                    Text("转出 " + pair.debit.account + " · 来源 " + pair.debit.source)
                    Text(pair.debit.original)
                    Text("转入 " + pair.credit.account + " · 来源 " + pair.credit.source)
                    Text(pair.credit.original)
                    Text("只调整两个账户的余额，收支与净资产不变。撤回后保留原件和操作历史。")
                }
            } else if let item = p.command.investment {
                InvestmentConfirmation(model: model, journal: journal, item: item, changes: p.command.changes)
            } else if let revision = p.command.claims {
                ClaimConfirmation(model: model, journal: journal, claims: revision.claims, verified: Set(p.claimDocuments.keys))
            } else if let revision = p.command.schedule {
                PaymentPlanConfirmation(model: model, journal: journal, schedule: revision.schedule, payment: revision.paid, paymentDate: p.command.changes.first?.replacement?.business_date ?? "")
            } else if let savings = p.command.savings {
                SavingsConfirmation(model: model, journal: journal, revision: savings)
            } else if let plan = p.command.budget?.budget.plan {
                Section("核对各月预算") {
                    BudgetDetails(model: model, journal: journal, plan: plan)
                    Text("保存预算不会修改实际余额。")
                }
            } else if let revision = p.command.observation {
                Section(revision.parent == nil ? "新增标的" : "保存标的新版本") {
                    WatchDetail(value: revision.snapshot)
                    Text("仅保存自选、笔记和报价，持仓与实际余额保持不变。")
                }
            } else if let revision = p.command.scenario {
                Section(revision.parent == nil ? "确认保存新情景" : "确认保存情景新版本") {
                    CashScenarioDetail(value: revision.scenario, model: model)
                    Text("仅保存本机测算，实际余额和流水保持不变。")
                }
            } else if let report = p.command.report {
                ReportDetail(report: report, journal: journal)
            } else {
                Section("确认变动") {
                    if let link = p.command.originalLink {
                        Text(link.attaching ? "将原件关联到此版本的流水" : "解除关联并保留原件")
                        Text("原件 " + link.document)
                        Text("流水 " + link.transaction)
                        if let tx = journal.ledger.transactions.first(where: { $0.id == link.transaction }),
                           journal.heads[tx.id] == link.head {
                            Text(tx.business_date + " · " + (tx.note ?? ""))
                            ForEach(tx.entries.indices, id: \.self) { index in
                                LabeledContent(tx.entries[index].account, value: model.money(tx.entries[index].amount))
                            }
                        } else { Text("原流水版本已失效。") }
                        Text("仅在本机保存关联，不更改余额。")
                    }
                    if let evidence = p.command.bankEvidence?.first {
                        Text(evidence.target == nil ? "解除银行关联" : "关联钱包流水")
                        Text(evidence.day + " · " + evidence.account + " · " + model.money(evidence.amount))
                        Text("银行凭据 " + String(evidence.bank.prefix(12)))
                        if let target = evidence.target ?? journal.bankRecords[evidence.bank]?.target {
                            Text("钱包流水 " + target)
                        }
                        Text("仅变更核对记录，余额保持不变。")
                    }
                    if let adjustment = p.command.adjustment {
                        LabeledContent("目标账单余额", value: journal.ledger.currency.rawValue + " " + adjustment.balance)
                        Text("将差额计入调整权益，不计收入、支出或现金流。入账后请重新核对。")
                    }
                    if let check = p.command.reconciliation {
                        Text(check.account + " · " + check.through)
                        LabeledContent("账单与账面一致", value: journal.ledger.currency.rawValue + " " + check.balance)
                        Text("仅保存核对记录，不修改余额。")
                    }
                    ForEach(p.command.changes, id: \.txID) { change in
                        if let t = change.replacement {
                            if change.parent != nil { Text("更正流水 " + change.txID) }
                            Text(t.business_date + " " + (t.note ?? ""))
                            if let hold=t.refundHold {
                                if let source=hold.receipt {
                                    Text("认领到账 "+source+"，冲减原费用，不再增加资金。关联记录将锁定。")
                                    if let purchase=t.original_tx_id,let original=journal.ledger.transactions.first(where:{ $0.id==purchase }) {
                                        Text("原消费 "+original.business_date+" · "+original.id)
                                        ForEach(original.entries.indices,id:\.self) { n in
                                            Text(original.entries[n].account+" · "+model.money(original.entries[n].amount))
                                        }
                                    }
                                } else { Text("未匹配退款到账，增加资金和暂记负债，不记收入。") }
                            }
                            if t.initialLabelIDs != nil { LabeledContent("本机标签",value:journal.labelNames(for:t).joined(separator:"、")) }
                            if let channel=t.paymentChannel { LabeledContent("本机支付渠道",value:channel) }
                            if let merchant = t.privateMerchant { LabeledContent("本机商户",value:merchant) }
                            if let source = t.strong_key { Text("来源 " + source) }
                            if let original = t.original_tx_id { Text("原交易 " + original) }
                            ForEach(t.entries.indices, id: \.self) { index in
                                let entry = t.entries[index]
                                LabeledContent(entry.account + (entry.amount > 0 ? " · 借" : " · 贷"), value: model.money(abs(entry.amount)))
                            }
                        }
                        else if let old = journal.ledger.transactions.first(where: { $0.id == change.txID }) {
                            Text("撤销 " + old.business_date + " " + (old.note ?? ""))
                        }
                    }
                    ForEach(p.after.balances.keys.sorted(), id: \.self) { account in
                        let before = p.before.balances[account]
                        let after = p.after.balances[account]
                        if before != after {
                            let label = account == Reconciliation.equity ? "调整权益" : account
                            let liability = journal.ledger.accounts[account] == .liability
                            let from = liability ? -(before ?? 0) : (before ?? 0)
                            let to = liability ? -(after ?? 0) : (after ?? 0)
                            LabeledContent(label, value: model.money(from) + " → " + model.money(to))
                        }
                    }
                    LabeledContent("净消费", value: model.money(p.before.expense) + " → " + model.money(p.after.expense))
                }
            }
            if p.command.account != nil {
                Button("确认账户设置") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.preferences != nil {
                Button("确认保存本账本设置") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.withdrawal != nil {
                Button("确认撤回以上项目", role: .destructive) { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if let link = p.command.originalLink {
                Button(link.attaching ? "确认关联" : "确认解除关联") {
                    Task { await model.confirm() }
                }.frame(minHeight: 48)
            } else if p.command.bankEvidence != nil {
                Button("确认核对变更") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.schedule != nil {
                Button("确认本机付款计划") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.savings != nil {
                Button("确认本机分配") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.budget != nil {
                Button("确认保存预算") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.observation != nil {
                Button("确认保存标的") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.scenario != nil {
                Button("确认保存情景") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if p.command.report != nil {
                Button("确认保存月报") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else if let change = p.command.changes.first, change.parent != nil {
                Button(change.replacement == nil ? "确认撤销流水" : "确认更正流水") { Task { await model.confirm() } }.frame(minHeight: 48)
            } else {
                Button(p.command.adjustment != nil ? "确认余额调整" : (p.command.reconciliation == nil ? "确认入账" : "确认核对")) { Task { await model.confirm() } }.frame(minHeight: 48)
            }
            Button("取消", role: .cancel) { Task { await model.cancel() } }
        }
    }
}
#endif
