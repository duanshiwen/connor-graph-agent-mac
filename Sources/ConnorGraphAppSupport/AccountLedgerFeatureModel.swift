import Foundation
import Observation
import ConnorGraphAgent

private final class AccountLedgerObservation: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}
private struct AccountLedgerSnapshot: Sendable {
    var books: [[String: ConnorJSONValue]]
    var selectedID: String? = nil
    var accounts: [[String: ConnorJSONValue]]
    var transactions: [[String: ConnorJSONValue]]
    var summary: [String: ConnorJSONValue]
    var reports: [[String: ConnorJSONValue]] = []
    var drafts: [[String: ConnorJSONValue]] = []
    var reviews: [[String: ConnorJSONValue]] = []
    var batches: [[String: ConnorJSONValue]] = []
    var identityPlans: [[String: ConnorJSONValue]] = []
    var conflicts: [[String: ConnorJSONValue]] = []
}
@MainActor @Observable public final class AccountLedgerFeatureModel {
    @ObservationIgnored public var expenseProvider: (@MainActor () -> AnyAgentModelProvider?)?
    @ObservationIgnored public weak var contactIdentity: AppUserIdentityStore?
    @ObservationIgnored private var csvIdentityCommitRequests: [String: (basis: String,request: String)] = [:]
    func csvIdentityCommitRequest(owner: String,book: String,plan: String,basis: String) -> String { let key = owner + "|" + book + "|" + plan; if let saved = csvIdentityCommitRequests[key], saved.basis == basis { return saved.request }; let request = UUID().uuidString; csvIdentityCommitRequests[key] = (basis,request); return request }
    public let runtime: AccountLedgerRuntime
    public var books: [[String: ConnorJSONValue]] = []
    public var accounts: [[String: ConnorJSONValue]] = []
    public var transactions: [[String: ConnorJSONValue]] = []
    public var conflicts: [[String: ConnorJSONValue]] = []
    public var reports: [[String: ConnorJSONValue]] = []
    public var drafts: [[String: ConnorJSONValue]] = []
    public var reviews: [[String: ConnorJSONValue]] = []
    public var batches: [[String: ConnorJSONValue]] = []
    public var identityPlans: [[String: ConnorJSONValue]] = []
    public private(set) var dataRevision = 0
    public var summary: [String: ConnorJSONValue] = [:]
    public var scheduleReminderSettings = false
    public var selectedOccurrenceDate: String?
    public var selectedScheduleID: String?
    public var scheduleListOffset = 0
    public var includeEndedSchedules = false
    public var selectedGoalID: String?
    public var goalListOffset = 0
    public var includeEndedGoals = false
    public var selectedAllocationAccountID: String?
    public var allocationListOffset = 0
    @ObservationIgnored var alertDrafts: [String: AccountLedgerAlertDraft] = [:]
    @ObservationIgnored var carryDrafts: [String: AccountLedgerCarryDraft] = [:]
    @ObservationIgnored var allocationDrafts: [String: AccountLedgerAllocationDraft] = [:]
    @ObservationIgnored var goalDrafts: [String: AccountLedgerGoalDraft] = [:]
    public var selectedBudgetID: String?
    public var selectedBudgetContribution: [String: ConnorJSONValue]?
    public var budgetListOffset = 0
    public var includeArchivedBudgets = false
    public var selectedBookID: String?
    public var listSection: String?
    public var selectedAccountID: String?
    public var selectedConflictKey: String?
    public var selectedTransactionID: String?
    public var selectedDraftID: String?
    public var selectedReviewID: String?
    public var selectedBatchID: String?
    public var selectedIdentityPlanID: String?
    public var section = "总览"
    public var form = ""
    public var query = ""
    public var detailActive = false
    var ledgerDateFilter = ""
    var ledgerPaymentFilter = ""
    var ledgerCategoryFilter = ""
    var ledgerVisibleCount = 100
    @ObservationIgnored var scheduleSuggestion:(name:String,day:String)?
    @ObservationIgnored private var homeSessions: [String:LedgerHomeSession] = [:]
    public func preparePrivateExpense(_ prompt:String) -> Bool {
        guard dataScope == runtime.contextStamp, selectedBook?["archived"] != .bool(true) else { return false }
        let local = homeSession(selectedBookID ?? "")
        guard !local.restoreFailed,!local.masked,!local.busy,local.lines.isEmpty,local.input.isEmpty else { return false }
        open("总览")
        local.input = prompt
        local.privateInputPending = true
        return true
    }
    func homeSession(_ book: String) -> LedgerHomeSession {
        let key = runtime.contextStamp + "|" + book
        if let session = homeSessions[key] { return session }
        let session = LedgerHomeSession()
        do { session.restore(try runtime.service.store.readHome(book,stamp:runtime.contextStamp)) }
        catch { session.restoreFailed = true; session.masked = true }
        homeSessions[key] = session
        return session
    }
    public var errorMessage: String?
    public var saving = false
    @ObservationIgnored private let observation = AccountLedgerObservation()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadedScope = ""
    public init(runtime: AccountLedgerRuntime) {
        self.runtime = runtime
        observation.token = NotificationCenter.default.addObserver(forName: AccountLedgerRuntime.didChange, object: nil, queue: nil) { [weak self] _ in Task { @MainActor in self?.reload() } }
        reload()
    }
    public var dataScope: String { loadedScope }
    public func canDiscardOpeningCandidate(_ tx: [String: ConnorJSONValue]) -> Bool {
        let id = AccountLedgerContract.text(tx,"id")
        return runtime.contextStamp == dataScope && AccountLedgerContract.text(tx,"bookId") == selectedBookID && AccountLedgerBusinessRules.canDiscardOpening(tx,accounts: accounts) && !conflicts.contains { ["finance_books","finance_accounts"].contains(AccountLedgerContract.text($0,"collection")) || AccountLedgerContract.text($0,"id") == id }
    }
    public func canDiscardAdjustmentCandidate(_ tx: [String: ConnorJSONValue]) -> Bool {
        guard runtime.contextStamp == dataScope, AccountLedgerContract.text(tx,"bookId") == selectedBookID else { return false }
        return (try? AccountLedgerAdjustment.canDiscard(tx,accounts: accounts,transactions: transactions,conflicts: conflicts)) ?? false
    }
    public func openNotification(_ target: AccountLedgerNotificationLink) async -> Bool {
        guard runtime.scope == target.accountScope else { return false }; let scope = runtime.contextStamp; let service = runtime.service; generation &+= 1; let expected = generation
        do {
            let valid = try await Task.detached(priority: .userInitiated) {
                let retained = try target.budgetID.isEmpty ? service.retainedReminderNotificationIDs() : service.retainedBudgetNotificationIDs()
                guard retained.contains(target.noticeID) else { return false }
                return try service.store.inContext(expected: scope) { try service.store.transaction {
                guard let book = try service.store.get(collection:"finance_books",id:target.bookID),
                      book["archived"] != .bool(true) else { return false }
                if !target.budgetID.isEmpty { guard service.store.scope == target.accountScope,let n = try service.store.get(collection: "finance_plans",id: target.noticeID) else { return false }; return AccountLedgerContract.text(n,"kind") == "budget_alert_notice" && AccountLedgerContract.text(n,"bookId") == target.bookID && AccountLedgerContract.text(n,"budgetId") == target.budgetID && AccountLedgerContract.text(n,"fromDate") == target.dueDate }
                guard service.store.scope == target.accountScope, let n = try service.store.get(collection: "finance_plans",id: target.noticeID), let p = try service.store.get(collection: "finance_plans",id: target.scheduleID) else { return false }; return AccountLedgerContract.text(n,"kind") == "schedule_notice" && AccountLedgerContract.text(n,"bookId") == target.bookID && AccountLedgerContract.text(n,"scheduleId") == target.scheduleID && AccountLedgerContract.text(n,"dueDate") == target.dueDate && AccountLedgerContract.text(p,"kind") == "schedule" && AccountLedgerContract.text(p,"bookId") == target.bookID
            } } }.value
            guard valid, runtime.contextStamp == scope, generation == expected else { return false }; loadedScope = scope; selectBook(target.bookID); if !target.budgetID.isEmpty { showBudget(target.budgetID); form = "budget-alert"; detailActive = true; return true }; showSchedule(target.scheduleID); selectedOccurrenceDate = target.dueDate; detailActive = true; return true
        } catch { if runtime.contextStamp == scope { errorMessage = "这项提醒的账号或计划资料已变化，请从财务入口重新查看。" }; return false }
    }
    public func showSchedule(_ id: String) { scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = id; selectedBudgetID = nil; selectedBudgetContribution = nil; section = "周期计划"; listSection = "周期计划"; form = ""; detailActive = true; reload() }
    public func showGoal(_ id: String) { scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = nil; selectedBudgetContribution = nil; selectedBudgetID = nil; selectedGoalID = id; selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; section = "储蓄目标"; listSection = "储蓄目标"; form = ""; detailActive = true; reload() }
    public func showBudget(_ id: String) { selectedBudgetID = id; selectedBudgetContribution = nil; section = "预算"; listSection = "预算"; form = ""; detailActive = true; reload() }
    public func showIdentityPlan(_ id: String) { selectedIdentityPlanID = id; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; section = "导入草稿"; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func open(_ section: String) { ledgerDateFilter = ""; ledgerPaymentFilter = ""; ledgerCategoryFilter = ""; ledgerVisibleCount = 100; scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = nil; selectedGoalID = nil; selectedBudgetID = nil; selectedBudgetContribution = nil; selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; self.section = section; listSection = section == "总览" ? nil : section; form = ""; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; detailActive = section == "总览"; query = ""; reload() }
    public func showEntry() { scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = nil; selectedGoalID = nil; selectedBudgetID = nil; selectedBudgetContribution = nil; selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; listSection = nil; section = "总览"; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = false; reload() }
    public func showBatch(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = id; selectedReviewID = nil; selectedDraftID = nil; section = "导入草稿"; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func showReview(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedDraftID = nil; selectedReviewID = id; section = "导入草稿"; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func showDraft(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = id; section = "导入草稿"; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func showTransaction(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; section = "流水"; selectedTransactionID = id; selectedAccountID = nil; selectedConflictKey = nil; form = ""; detailActive = true }
    public func showCategory(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; section = "收支分类"; selectedAccountID = id; selectedTransactionID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func showAccount(_ id: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; section = "账户"; selectedAccountID = id; selectedTransactionID = nil; selectedConflictKey = nil; form = ""; detailActive = true; reload() }
    public func showConflict(_ key: String) { selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; section = "待核对"; selectedConflictKey = key; selectedTransactionID = nil; selectedAccountID = nil; form = ""; detailActive = true; reload() }
    public func selectBook(_ id: String?) { if selectedBookID != id { goalListOffset = 0; allocationListOffset = 0 }; selectedGoalID = nil; selectedBookID = id; accounts = []; transactions = []; conflicts = []; reports = []; drafts = []; reviews = []; batches = []; identityPlans = []; summary = [:]; showEntry() }
    public func back() {
        if form == "budget-alert" { form = ""; detailActive = true; return }; if form == "budget-alert-list" { form = ""; selectedBudgetID = nil; detailActive = false; return }
        if form == "budget-carry" { form = ""; detailActive = true; return }; if form == "budget-carry-list" { form = ""; selectedBudgetID = nil; detailActive = false; return }
        if selectedOccurrenceDate != nil { selectedOccurrenceDate = nil }
        else if scheduleReminderSettings { scheduleReminderSettings = false }
        else if selectedBudgetContribution != nil { selectedBudgetContribution = nil }
        else if !form.isEmpty { form = ""; detailActive = section == "储蓄目标" ? selectedGoalID != nil : section == "周期计划" ? selectedScheduleID != nil : section == "预算" ? selectedBudgetID != nil : listSection == nil && selectedBookID != nil }
        else if detailActive { selectedGoalID = nil; scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = nil; selectedBudgetID = nil; selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; detailActive = false }
        else if listSection != nil { showEntry() }
    }
    public var selectedBook: [String: ConnorJSONValue]? { books.first { AccountLedgerContract.text($0, "id") == selectedBookID } }
    public var currency: String { selectedBook.map { AccountLedgerContract.text($0, "currency") } ?? "CNY" }
    public func reload() {
        generation += 1; let expectedGeneration = generation; let scope = runtime.contextStamp; let service = runtime.service
        if loadedScope != scope { homeSessions.removeAll(); ledgerDateFilter = ""; ledgerPaymentFilter = ""; ledgerCategoryFilter = ""; loadedScope = scope; selectedGoalID = nil; goalListOffset = 0; allocationListOffset = 0; includeEndedGoals = false; goalDrafts.removeAll(); allocationDrafts.removeAll(); carryDrafts.removeAll(); alertDrafts.removeAll(); selectedAllocationAccountID = nil; books = []; accounts = []; transactions = []; conflicts = []; reports = []; drafts = []; reviews = []; batches = []; identityPlans = []; summary = [:]; selectedBookID = nil; scheduleReminderSettings = false; selectedOccurrenceDate = nil; selectedScheduleID = nil; scheduleListOffset = 0; includeEndedSchedules = false; selectedBudgetID = nil; selectedBudgetContribution = nil; budgetListOffset = 0; includeArchivedBudgets = false; selectedIdentityPlanID = nil; selectedBatchID = nil; selectedReviewID = nil; selectedDraftID = nil; selectedTransactionID = nil; selectedAccountID = nil; selectedConflictKey = nil; listSection = nil; self.section = "总览"; form = ""; query = ""; errorMessage = nil; detailActive = false }
        let selectedID = selectedBookID; let section = self.section
        Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) { () -> AccountLedgerSnapshot in
                    return try service.store.inContext(expected: scope) {
                        let books = try service.store.list(collection: "finance_books")
                        let selected = books.first { AccountLedgerContract.text($0, "id") == selectedID } ?? books.first
                        guard let selected else { return AccountLedgerSnapshot(books: books, accounts: [], transactions: [], summary: [:]) }
                        let id = AccountLedgerContract.text(selected, "id"); var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: AccountLedgerContract.text(selected, "timeZone")) ?? .current
                        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))!; let end = calendar.date(byAdding: .month, value: 1, to: start)!
                        let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
                        let conflicts = try service.store.conflicts(bookID: id).map { conflict in
                            var result = conflict
                            result["local"] = .object(try service.store.get(collection: AccountLedgerContract.text(conflict,"collection"),id: AccountLedgerContract.text(conflict,"id")) ?? [:])
                            return result
                        }
                        let tomorrow = calendar.date(byAdding: .day,value: 1,to: Date())!
                        let from = section == "待核对" || section == "账户" ? "0001-01-01" : formatter.string(from: start)
                        let to = section == "待核对" ? "9999-12-31" : section == "账户" ? formatter.string(from: tomorrow) : formatter.string(from: end)
                        let summary: [String: ConnorJSONValue] = section == "流水" ? [:] : (try? service.summary(bookID: id,from: from,toExclusive: to)) ?? [:]
                        let batches = section == "导入草稿" ? try service.store.list(collection: "finance_batches",bookID: id) : []
                        return AccountLedgerSnapshot(books: books,selectedID: id,accounts: try service.store.list(collection: "finance_accounts",bookID: id),transactions: try service.store.list(collection: "finance_transactions",bookID: id),summary: summary,reports: section == "账户" ? try service.store.list(collection: "finance_reports",bookID: id) : [],drafts: batches.filter { AccountLedgerContract.text($0,"kind") == "csv_draft" },reviews: batches.filter { AccountLedgerContract.text($0,"kind") == "csv_review" }.sorted { AccountLedgerContract.text($0,"recordedAt") > AccountLedgerContract.text($1,"recordedAt") },batches: batches.filter { AccountLedgerContract.text($0,"kind") == "csv_commit" }.sorted { AccountLedgerContract.text($0,"recordedAt") > AccountLedgerContract.text($1,"recordedAt") },identityPlans: batches.filter { AccountLedgerContract.text($0,"kind") == "csv_identity_plan" }.sorted { AccountLedgerContract.text($0,"recordedAt") > AccountLedgerContract.text($1,"recordedAt") },conflicts: conflicts)
                }
                }.value
                guard let self, self.generation == expectedGeneration, self.runtime.contextStamp == scope else { return }
                self.books = data.books; self.selectedBookID = data.selectedID; self.accounts = data.accounts; self.transactions = data.transactions; self.summary = data.summary; self.conflicts = data.conflicts; self.reports = data.reports; self.drafts = data.drafts; self.reviews = data.reviews; self.batches = data.batches; self.identityPlans = data.identityPlans; self.dataRevision &+= 1; self.errorMessage = nil
            } catch { if let self, self.generation == expectedGeneration, self.runtime.contextStamp == scope { self.errorMessage = error.localizedDescription } }
        }
    }
    @discardableResult public func perform(_ action: @escaping @Sendable (AccountLedgerService) throws -> Void) async -> Bool {
        guard !saving else { return false }; saving = true; defer { saving = false }
        let service = runtime.service; let scope = runtime.contextStamp; let bookID = selectedBookID
        do {
            try await Task.detached(priority: .userInitiated) { try service.store.inContext(expected: scope) { try action(service) } }.value
            guard runtime.contextStamp == scope, selectedBookID == bookID else { return false }; reload(); return true
        } catch { if runtime.contextStamp == scope { errorMessage = error.localizedDescription }; return false }
    }
    public func createBook(name: String, currency: String, zone: String, request: String) async -> Bool {
        guard !saving else { return false }; saving = true; defer { saving = false }
        let service = runtime.service; let scope = runtime.contextStamp
        do {
            let created = try await Task.detached { try service.store.inContext(expected: scope) { try service.createBook(name: name, currency: currency, timeZone: zone, requestID: request) } }.value
            guard runtime.contextStamp == scope else { return false }; accounts = []; transactions = []; conflicts = []; reports = []; drafts = []; reviews = []; batches = []; identityPlans = []; summary = [:]; selectedBookID = AccountLedgerContract.text(created, "id"); reload(); return true
        } catch { if runtime.contextStamp == scope { errorMessage = error.localizedDescription }; return false }
    }
}
