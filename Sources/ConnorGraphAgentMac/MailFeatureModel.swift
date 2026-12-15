import Foundation
import FinanceCore
import Observation
import ConnorGraphCore
import ConnorGraphAppSupport

@MainActor
@Observable
final class MailFeatureModel {
    enum Event { case operationSucceeded; case operationFailed(String) }
    enum ModelError: LocalizedError {
        case storeUnavailable

        var errorDescription: String? {
            switch self {
            case .storeUnavailable:
                "邮件存储尚未初始化，请重新启动应用后再试。"
            }
        }
    }
    typealias SyncServiceFactory = @Sendable () -> MailIMAPInitialSyncService

    var presentation: NativeMailBrowserPresentation = .empty {
        didSet {
            bodyDisplayCache.removeAll()
            bodyDisplayCacheOrder.removeAll()
            preparedHTMLCache.removeAll()
            rebuildListProjection()
        }
    }
    var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            rebuildListProjection()
            reloadForCurrentListFilters()
        }
    }
    var listDirectionFilter: MailMessageDirectionFilter = .all {
        didSet {
            guard listDirectionFilter != oldValue else { return }
            rebuildListProjection()
            reloadForCurrentListFilters()
        }
    }
    private(set) var sharedMessages: [SharedMailMessage] = []
    private(set) var totalMailCount = 0
    private(set) var listPresentation: NativeMailBrowserPresentation = .empty
    @ObservationIgnored private var localMessageIDs: Set<MailMessageID> = []

    func sharedMessage(id: MailMessageID?) -> SharedMailMessage? {
        guard let id else { return nil }
        return sharedMessages.first { $0.id == id.rawValue }
    }
    @ObservationIgnored private let sharedMailStore: SharedMailStore?
    private(set) var filteredListMessages: [MailMessageSummary] = []
    private(set) var visibleListMessages: [MailMessageSummary] = []
    private(set) var visibleListMessageIDs: Set<MailMessageID> = []
    private(set) var listProjectionRevision: UInt64 = 0
    private(set) var isLoadingNextPage = false
    @ObservationIgnored private weak var financeSelection: FinanceSelectedMail?
    var selectedAccountID: MailAccountID? {
        didSet { if oldValue != selectedAccountID { financeSelection?.revoke() } }
    }
    var selectedMailboxID: MailMailboxID?
    var selectedMessageID: MailMessageID? {
        didSet { if oldValue != selectedMessageID { financeSelection?.revoke() } }
    }
    private(set) var selectedMessageSummary: MailMessageSummary?
    private(set) var navigationTargetID: MailMessageID?
    private(set) var navigationMessage: String?
    private(set) var preferences = MailPreferences()
    var isPresentingAddAccountSheet = false
    private(set) var isSyncing = false
    private(set) var syncMessage: String?
    private(set) var isSyncStatusBannerDismissed = false
    private(set) var errorMessage: String?

    var showsSyncStatusBanner: Bool {
        isSyncing && syncMessage != nil && !isSyncStatusBannerDismissed
    }

    /// 关闭当前同步状态提示；下一次新同步开始时自动恢复显示。
    func dismissSyncStatusBanner() {
        isSyncStatusBannerDismissed = true
    }

    @ObservationIgnored private let store: FileBackedMailSourceStore?
    @ObservationIgnored private let preferencesStore: (any MailPreferencesStore)?
    @ObservationIgnored private let credentialStore: AppMailCredentialStore
    @ObservationIgnored private let draftStore: (any MailDraftRepository)?
    @ObservationIgnored private let syncServiceFactory: SyncServiceFactory
    @ObservationIgnored private let bodyBackfillService: MailBodyBackfillService
    @ObservationIgnored private var isBodyBackfillRunning = false
    @ObservationIgnored private var bodyBackfillTask: Task<Void, Never>?
    @ObservationIgnored private var cacheReloadTask: Task<Void, Never>?
    @ObservationIgnored private var cacheObserver: NSObjectProtocol?
    @ObservationIgnored private var reloadGeneration: UInt64 = 0
    @ObservationIgnored private let listPageSize = 50
    @ObservationIgnored private var nextListPageCursor: String?
    @ObservationIgnored private var loadedListQuery = ""
    @ObservationIgnored private var loadedListDirection: MailMessageDirectionFilter = .all
    @ObservationIgnored private var bodyDisplayCache: [MailMessageID: MailBodyDisplayPresentation] = [:]
    @ObservationIgnored private var bodyDisplayCacheOrder: [MailMessageID] = []
    @ObservationIgnored let preparedHTMLCache = MailHTMLRenderCache(capacity: 8, byteCapacity: 4 * 1_024 * 1_024)
    @ObservationIgnored private var ownedTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var isShutdown = false
    @ObservationIgnored var sourceSetChanged: @MainActor () async throws -> Void = {}
    @ObservationIgnored var onEvent: ((Event) -> Void)?

    init(
        store: FileBackedMailSourceStore?,
        preferencesStore: (any MailPreferencesStore)?,
        credentialStore: AppMailCredentialStore = AppMailCredentialStore(),
        draftStore: (any MailDraftRepository)? = nil,
        sharedMailStore: SharedMailStore? = nil,
        syncServiceFactory: @escaping SyncServiceFactory = { MailIMAPInitialSyncService(messageLimit: 0) },
        bodyBackfillService: MailBodyBackfillService = MailBodyBackfillService(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.store = store
        self.sharedMailStore = sharedMailStore
        self.preferencesStore = preferencesStore
        self.credentialStore = credentialStore
        self.draftStore = draftStore
        self.syncServiceFactory = syncServiceFactory
        self.bodyBackfillService = bodyBackfillService
        cacheObserver = notificationCenter.addObserver(forName: .connorMailCacheDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.enqueueCacheReload() }
        }
    }

    var agentRuntime: MailRuntime? {
        guard let store else { return nil }
        return MailRuntime(repository: store, cache: store, draftStore: draftStore ?? MailDraftStore(), credentialStore: credentialStore, preferencesStore: preferencesStore)
    }
    var sourceRepository: (any MailSourceRepository)? { store }
    var sharedStoreForTests: FileBackedMailSourceStore? { store }

    private func enqueueCacheReload() {
        cacheReloadTask?.cancel()
        cacheReloadTask=Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.reload()
        }
    }

    func reload() async {
        guard !isShutdown else { return }
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let replicas = sharedMailStore
        do {
            let values=try await Task.detached(priority: .utility) { try replicas?.visible() ?? [] }.value
            guard generation==reloadGeneration, !isShutdown else { return }
            sharedMessages=values
            rebuildListProjection()
        } catch {
            guard generation==reloadGeneration else { return }
            errorMessage="邮件读取失败：\(error.localizedDescription)"
        }
        guard let store else { return }
        do {
            let allLocalIDs = Set(try await store.allMessageIDs())
            let requestedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedDirection = listDirectionFilter
            let (loaded, nextCursor) = try await store.presentationPage(MailMessagePageRequest(
                query: requestedQuery,
                direction: requestedDirection,
                pageSize: listPageSize
            ))
            let loadedPreferences = try await reconciledPreferences(accounts: loaded.accounts)
            guard !Task.isCancelled, !isShutdown, generation == reloadGeneration else { return }
            loadedListQuery = requestedQuery
            loadedListDirection = requestedDirection
            nextListPageCursor = nextCursor
            localMessageIDs = allLocalIDs
            presentation = loaded
            preferences = loadedPreferences
            repairSelection()
            reportSuccess()
        } catch is CancellationError { return }
        catch {
            guard !isShutdown, generation == reloadGeneration else { return }
            reportFailure("无法加载邮件缓存：\(error.localizedDescription)")
        }
    }

    func fallbackSearchResults(query: String, now: Date, limit: Int) -> [NativeSearchResult] {
        let normalized = query.lowercased()
        return listPresentation.messages.filter { message in
            normalized.isEmpty || message.subject.lowercased().contains(normalized)
                || message.snippet.lowercased().contains(normalized)
                || message.from.email.lowercased().contains(normalized)
                || (message.from.name?.lowercased().contains(normalized) ?? false)
                || message.to.contains { $0.email.lowercased().contains(normalized) || ($0.name?.lowercased().contains(normalized) ?? false) }
                || sharedMessage(id: message.id).map { $0.mailboxAddress.lowercased().contains(normalized) || $0.bodyText.lowercased().contains(normalized) } == true
        }.sorted { $0.date > $1.date }.prefix(limit).map { message in
            NativeSearchResult(id: "mail:\(message.id.rawValue)", sourceKind: .mail, externalID: message.id.rawValue, sourceInstanceID: message.accountID.rawValue, title: message.subject.isEmpty ? "(No subject)" : message.subject, snippet: [message.from.name ?? message.from.email, message.snippet].filter { !$0.isEmpty }.joined(separator: " · "), score: 1, lexicalScore: 1, freshnessScore: 0, fieldScore: 0, temporal: NativeSearchTemporalMetadata(primaryTime: message.date, primaryTimeKind: .sentAt, receivedAt: message.date, sentAt: message.date, indexedAt: now), resultTimeLabel: message.date.connorLocalFormatted(date: .medium, time: .short))
        }
    }

    func openSearchResult(_ result: NativeSearchResult) {
        searchQuery = ""
        guard let messageID = Self.messageID(from: result) else {
            syncMessage = "无法打开这封邮件：搜索结果缺少有效 messageID。"; return
        }
        if let message = listPresentation.message(id: messageID) ?? legacyMatch(messageID) { selectMessage(message); return }
        selectedMessageID = messageID
        navigationTargetID = messageID
        navigationMessage = "正在打开搜索结果中的邮件…"
        startOwnedTask { [weak self] in await self?.loadAndSelectMessageIfNeeded(messageID) }
    }

    static func normalizeIDForSearchIndex(_ rawID: String) -> String {
        var value = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("mail:") { value = String(value.dropFirst(5)) }
        if value.hasPrefix("mail-") { value = String(value.dropFirst(5)) }
        return value.replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: "@", with: "-").replacingOccurrences(of: ".", with: "-")
    }

    func selectMessageFromList(_ message: MailMessageSummary) { selectMessage(message) }

    /// 手机式布局下返回列表：清除当前消息选择。
    func clearMessageSelection() {
        selectedMessageID = nil
        selectedMessageSummary = nil
        navigationTargetID = nil
    }

    /// 右键菜单「标记为已读 / 标记为未读」：更新本地缓存并触发列表刷新。
    func setReadState(messageIDs: [MailMessageID], isRead: Bool) async {
        guard !isShutdown, let runtime = agentRuntime else { return }
        let messageIDs = messageIDs.filter { sharedMessage(id: $0) == nil }
        guard !messageIDs.isEmpty else { return }
        do {
            try await runtime.setReadState(messageIDs: messageIDs, isRead: isRead)
            await reload()
        } catch is CancellationError {
            return
        } catch {
            reportFailure("无法更新邮件已读状态：\(error.localizedDescription)")
        }
    }
    // Called only by an authenticated native host. Never invoke the display
    // loader here: it can initiate a remote backfill when the body is absent.
    func selectedLocalFinanceMail(owner: String, epoch: String, sessionID: String) -> FinanceSelectedMail? {
        financeSelection?.revoke()
        guard !isShutdown, store != nil, let summary = selectedMessageForDetail(),
              summary.id == selectedMessageID, summary.accountID == selectedAccountID,
              let address = presentation.account(id: summary.accountID)?.identities.first?.address.email
        else { return nil }
        let selection = FinanceSelectedMail(owner: owner, epoch: epoch, sessionID: sessionID,
                                            mailbox: address, sender: summary.from.email, date: summary.date) { [weak self] in
            guard let self, !self.isShutdown, let store = self.store,
                  self.selectedMessageID == summary.id, self.selectedAccountID == summary.accountID,
                  let detail = try await store.message(id: summary.id),
                  !self.isShutdown, self.selectedMessageID == summary.id, self.selectedAccountID == summary.accountID,
                  detail.id == summary.id, detail.summary == summary,
                  let body = detail.body, body.omittedReason == nil, let plain = body.plainText,
                  !plain.wasTruncated, plain.mimeType.lowercased().split(separator: ";").first == "text/plain",
                  plain.byteCount == plain.text.utf8.count, plain.byteCount <= (1 << 20)
            else { throw ModelError.storeUnavailable }
            return plain.text
        }
        financeSelection = selection
        return selection
    }

    func selectedMessageForDetail() -> MailMessageSummary? {
        if let message = listPresentation.message(id: selectedMessageID) { return message }
        return selectedMessageSummary?.id == selectedMessageID ? selectedMessageSummary : nil
    }
    func listMessages(direction: MailMessageDirectionFilter = .all) -> [MailMessageSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? presentation.unqueriedMessages(direction: direction) : presentation.messages(accountID: nil, mailboxID: nil, query: query, direction: direction)
    }

    func loadMoreListMessagesIfNeeded(currentMessageID: MailMessageID) {
        guard (presentation.messages.last?.id == currentMessageID || visibleListMessages.last?.id == currentMessageID),
              nextListPageCursor != nil,
              !isLoadingNextPage else { return }
        startOwnedTask { [weak self] in await self?.loadNextListPage() }
    }

    func presentAddAccountSheet() { isPresentingAddAccountSheet = true }

    func setDefaultSendAccount(_ accountID: MailAccountID) async {
        do {
            guard let account = presentation.account(id: accountID) else { reportFailure("无法设置默认发信账户：账户不存在"); return }
            guard let identity = account.identities.first(where: \.canSend) else { reportFailure("无法设置默认发信账户：该账户没有可发送身份"); return }
            let value = MailPreferences(defaultSendAccountID: account.id, defaultSendIdentityID: identity.id)
            preferences = value
            try await preferencesStore?.save(value)
            reportSuccess()
        } catch { reportFailure("无法保存默认发信账户：\(error.localizedDescription)") }
    }

    func loadBodyDisplay(for messageID: MailMessageID) async -> MailBodyDisplayPresentation {
        if let cached = bodyDisplayCache[messageID] { return cached }
        do {
            guard let detail = try await store?.message(id: messageID) else { return .init(kind: .error, text: "无法读取邮件正文：本地缓存中找不到这封邮件") }
            guard !Task.isCancelled else { return .loading }
            if MailBodyOnDemandFetchPlanner.hasDisplayableBody(detail) {
                let display = await MailBodyDisplayPresentation.preparing(detail: detail)
                cacheBodyDisplay(display, for: messageID)
                return display
            }
            do {
                let fetched = try await fetchAndCacheBody(detail)
                try Task.checkCancellation()
                let display = await MailBodyDisplayPresentation.preparing(detail: fetched)
                cacheBodyDisplay(display, for: messageID)
                return display
            } catch is CancellationError { return .loading }
            catch { let message = "无法按需读取邮件正文：\(error.localizedDescription)"; reportFailure(message); return .error(message, fallback: detail.summary.snippet) }
        } catch is CancellationError { return .loading }
        catch { let message = "无法读取邮件正文：\(error.localizedDescription)"; reportFailure(message); return .init(kind: .error, text: message) }
    }

    func addAccountAndPrepareSync(preset: MailAccountProviderPreset, displayName: String, email: String, credential: String, incomingHost: String, incomingPort: Int, outgoingHost: String, outgoingPort: Int) async throws {
        try await addAccountAndPrepareSync(displayName: displayName, email: email, provider: .genericIMAPSMTP, incomingHost: incomingHost, incomingPort: incomingPort, incomingSecurity: preset.incomingSecurity, outgoingHost: outgoingHost, outgoingPort: outgoingPort, outgoingSecurity: preset.outgoingSecurity, username: email, password: credential, authMode: preset.authMode)
    }

    func addAccountAndPrepareSync(displayName: String, email: String, provider: MailProviderKind, incomingHost: String, incomingPort: Int, incomingSecurity: MailConnectionSecurity, outgoingHost: String, outgoingPort: Int, outgoingSecurity: MailConnectionSecurity, username: String, password: String, authMode: MailAuthMode) async throws {
        guard let store else { throw ModelError.storeUnavailable }
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let accountID = MailAccountID(rawValue: normalizedEmail)
        let resolvedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? normalizedEmail : username.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = MailIdentity(id: MailIdentityID(rawValue: "identity-\(accountID.rawValue)"), displayName: displayName, address: MailAddress(name: displayName, email: normalizedEmail))
        let binding = AppMailCredentialStore.binding(accountID: accountID, email: resolvedUsername, authMode: authMode)
        let account = MailAccount(id: accountID, provider: provider, displayName: displayName.isEmpty ? email : displayName, identities: [identity], incoming: MailServerEndpoint(host: incomingHost, port: incomingPort, security: incomingSecurity, protocolKind: .imap), outgoing: MailServerEndpoint(host: outgoingHost, port: outgoingPort, security: outgoingSecurity, protocolKind: .smtp), credentialBinding: binding, username: resolvedUsername, health: MailAccountHealth(status: .unknown, summary: "Ready to sync"))
        let inbox = MailMailbox(id: MailMailboxID(rawValue: "\(accountID.rawValue)-inbox"), accountID: accountID, name: "Inbox", path: "INBOX", role: .inbox)
        try credentialStore.saveCredential(password, binding: binding)
        try await store.saveAccount(account); try await store.clearAccountDeletion(id: accountID); try await store.saveMailbox(inbox)
        selectedAccountID = accountID; selectedMailboxID = inbox.id
        isSyncStatusBannerDismissed = false
        syncMessage = "已添加邮箱：\(account.displayName)，正在全量同步全部邮箱文件夹…"
        await reload()
        isPresentingAddAccountSheet = false
        isSyncing = true
        startOwnedTask { [weak self] in
            await self?.syncNewAccount(accountID)
        }
    }

    func rebuildCacheAndRefresh() async -> String {
        do {
            guard let store else { return "Mail store unavailable" }
            isSyncStatusBannerDismissed = false
            try await store.clearCachedMailData(); await reload()
            let result = try await refreshForScheduledTask(sourceInstanceID: nil, runID: nil)
            let message = "已清空本地邮件缓存并重新同步。\(result)"; syncMessage = message; return message
        } catch { let message = "无法重建邮件缓存：\(error.localizedDescription)"; syncMessage = message; reportFailure(message); return message }
    }

    /// 手动刷新全部邮箱账户（增量同步；尚未同步过的账户走全量）。
    func refreshAllNow() {
        guard !isShutdown, !isSyncing else { return }
        isSyncing = true
        isSyncStatusBannerDismissed = false
        syncMessage = "正在同步全部邮箱…"
        startOwnedTask { [weak self] in
            guard let self else { return }
            defer { self.isSyncing = false }
            do {
                let summary = try await self.refreshForScheduledTask(sourceInstanceID: nil, runID: nil)
                guard !self.isShutdown else { return }
                self.syncMessage = summary
                self.reportSuccess()
            } catch is CancellationError {
                return
            } catch {
                guard !self.isShutdown else { return }
                let message = error.localizedDescription
                self.syncMessage = message
                self.reportFailure(message)
            }
        }
    }

    func refreshForScheduledTask(sourceInstanceID: String?, runID: String?) async throws -> String {
        guard let store else { throw ModelError.storeUnavailable }
        let accounts: [MailAccount]
        if let sourceInstanceID, !sourceInstanceID.isEmpty {
            guard let account = try await store.account(id: MailAccountID(rawValue: sourceInstanceID)) else { return "Mail account not found: \(sourceInstanceID)" }
            accounts = [account]
        } else { accounts = try await store.listAccounts() }
        guard !accounts.isEmpty else { return "No mail accounts configured" }
        let syncService = syncServiceFactory(); var count = 0; var summaries: [String] = []
        for account in accounts {
            let boxes = try await store.listMailboxes(accountID: account.id)
            let uids = try await storedUIDs(accountID: account.id, mailboxes: boxes, store: store)
            let validity = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0.status.syncCursor?.uidValidity) })
            let result = (!uids.isEmpty || boxes.contains { $0.status.lastSyncedAt != nil }) ? try await syncService.syncIncremental(account: account, storedUIDsByMailboxID: uids, storedUIDValidityByMailboxID: validity) : try await syncService.sync(account: account)
            try await store.saveAccount(result.account)
            for box in result.mailboxes { try await store.saveMailbox(box) }
            if !result.messages.isEmpty { try await store.saveMessagesBatch(result.messages) }
            count += result.messages.count; summaries.append("\(result.account.displayName)：\(result.account.health.summary)")
        }
        await reload()
        enqueueBodyBackfill()
        let summary = summaries.joined(separator: "；")
        if let sourceInstanceID, !sourceInstanceID.isEmpty { return "Mail refreshed account \(sourceInstanceID); synced \(count) message(s). \(summary)" }
        return "Mail refreshed \(accounts.count) account(s); synced \(count) message(s). \(summary)"
    }

    /// 同步完成后，排队在后台拉取本地缓存中缺少正文的邮件（仅文本，不落盘附件），
    /// 写回缓存并更新搜索索引，让聚合搜索可以按正文命中已发送等文件夹的邮件。
    /// 在 detached utility 任务中执行，避免占用主线程/主 actor；同一时间只允许一个
    /// 回填任务运行，应用关闭或取消时会取消当前任务。
    func enqueueBodyBackfill() {
        guard !isShutdown, !isBodyBackfillRunning, let store else { return }
        isBodyBackfillRunning = true
        let service = bodyBackfillService
        bodyBackfillTask = Task.detached(priority: .utility) {
            defer {
                Task { @MainActor [weak self] in
                    self?.isBodyBackfillRunning = false
                    self?.bodyBackfillTask = nil
                }
            }
            do {
                let saved = try await service.backfillMissingBodies(store: store)
                if saved > 0 {
                    NSLog("[Connor.Mail] body backfill saved %d message body(s)", saved)
                }
            } catch is CancellationError {
            } catch {
                NSLog("[Connor.Mail] body backfill failed: %@", error.localizedDescription)
            }
        }
    }

    func waitForPendingOperations() async { while !ownedTasks.isEmpty { for task in Array(ownedTasks.values) { await task.value } } }
    func shutdown(notificationCenter: NotificationCenter = .default) {
        guard !isShutdown else { return }; isShutdown = true; financeSelection?.revoke(); reloadGeneration &+= 1
        if let cacheObserver { notificationCenter.removeObserver(cacheObserver); self.cacheObserver = nil }
        for task in ownedTasks.values { task.cancel() }; ownedTasks.removeAll()
        cacheReloadTask?.cancel()
        cacheReloadTask=nil
        bodyBackfillTask?.cancel()
        bodyBackfillTask = nil
        bodyDisplayCache.removeAll()
        bodyDisplayCacheOrder.removeAll()
        preparedHTMLCache.removeAll()
    }

    private func rebuildListProjection() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        listPresentation = presentation.merging(sharedMessages: sharedMessages, localMessageIDs: localMessageIDs)
        totalMailCount = max(presentation.totalMailboxMessageCount, localMessageIDs.count) + listPresentation.messages.filter { $0.id.rawValue.hasPrefix("mail_") }.count
        let matchingSharedIDs = Set(sharedMessages.filter { mail in
            query.isEmpty || [mail.subject, mail.from, mail.mailboxAddress, mail.snippet, mail.bodyText].contains { $0.localizedCaseInsensitiveContains(query) }
        }.map(\.id))
        let candidates = listPresentation.unqueriedMessages(direction: listDirectionFilter)
        let nativeIDs: Set<MailMessageID>
        if query == loadedListQuery, listDirectionFilter == loadedListDirection {
            nativeIDs = Set(presentation.messages.map(\.id))
        } else {
            nativeIDs = Set(listMessages(direction: listDirectionFilter).map(\.id))
        }
        filteredListMessages = candidates.filter { nativeIDs.contains($0.id) || matchingSharedIDs.contains($0.id.rawValue) }
        visibleListMessages = filteredListMessages
        visibleListMessageIDs = Set(filteredListMessages.map(\.id))
        listProjectionRevision &+= 1
    }

    private func syncNewAccount(_ accountID: MailAccountID) async {
        defer { isSyncing = false }
        do {
            let summary = try await performFullSync(accountID: accountID)
            syncMessage = summary
            enqueueBodyBackfill()
        } catch {
            let message = error.localizedDescription
            syncMessage = "邮箱已添加，但同步失败：\(message)"
            reportFailure(message)
        }

        do {
            try await sourceSetChanged()
        } catch {
            let message = error.localizedDescription
            let prefix = syncMessage.map { "\($0) " } ?? ""
            syncMessage = "\(prefix)定时刷新任务创建失败：\(message)"
            reportFailure(message)
        }
    }

    private func performFullSync(accountID: MailAccountID) async throws -> String {
        guard let store else { throw ModelError.storeUnavailable }
        guard let account = try await store.account(id: accountID) else {
            throw NSError(
                domain: "Connor.MailSync",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "找不到刚添加的邮件账户：\(accountID.rawValue)"]
            )
        }

        let result = try await syncServiceFactory().sync(account: account)
        try await store.saveAccount(result.account)
        for mailbox in result.mailboxes {
            try await store.saveMailbox(mailbox)
        }
        if !result.messages.isEmpty {
            try await store.saveMessagesBatch(result.messages)
        }
        await reload()
        return "邮箱 \(accountID.rawValue) 全量同步完成；已同步 \(result.messages.count) 封邮件。\(result.account.health.summary)"
    }

    private func reloadForCurrentListFilters() {
        guard !isShutdown else { return }
        startOwnedTask { [weak self] in await self?.reload() }
    }

    private func loadNextListPage() async {
        guard !isShutdown, !isLoadingNextPage, let cursor = nextListPageCursor, let store else { return }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let direction = listDirectionFilter
        guard query == loadedListQuery, direction == loadedListDirection else { return }
        isLoadingNextPage = true
        defer { isLoadingNextPage = false }
        do {
            let page = try await store.messagePage(MailMessagePageRequest(
                query: query,
                direction: direction,
                pageSize: listPageSize,
                cursor: cursor
            ))
            guard !Task.isCancelled,
                  query == searchQuery.trimmingCharacters(in: .whitespacesAndNewlines),
                  direction == listDirectionFilter else { return }
            let existingIDs = Set(presentation.messages.map(\.id))
            let appended = page.messages.filter { !existingIDs.contains($0.id) }
            nextListPageCursor = page.nextCursor
            presentation = NativeMailBrowserPresentation(
                accounts: presentation.accounts,
                mailboxes: presentation.mailboxes,
                messages: presentation.messages + appended
            )
        } catch is CancellationError {
            return
        } catch {
            reportFailure("无法加载更多邮件：\(error.localizedDescription)")
        }
    }

    private func cacheBodyDisplay(_ display: MailBodyDisplayPresentation, for messageID: MailMessageID) {
        bodyDisplayCache[messageID] = display
        bodyDisplayCacheOrder.removeAll { $0 == messageID }
        bodyDisplayCacheOrder.append(messageID)
        while bodyDisplayCacheOrder.count > 8 {
            bodyDisplayCache.removeValue(forKey: bodyDisplayCacheOrder.removeFirst())
        }
    }

    private func reconciledPreferences(accounts: [MailAccount]) async throws -> MailPreferences {
        guard let preferencesStore else { return preferences }
        let loaded = try await preferencesStore.load(); let value = MailDefaultSendAccountReconciler.reconcile(preferences: loaded, accounts: accounts)
        if value != loaded { try await preferencesStore.save(value) }; return value
    }
    private func repairSelection() {
        if selectedAccountID == nil || presentation.account(id: selectedAccountID) == nil { selectedAccountID = presentation.defaultAccountID() }
        if selectedMailboxID == nil || presentation.mailbox(id: selectedMailboxID) == nil { selectedMailboxID = presentation.defaultMailboxID(for: selectedAccountID) }
        if let message = listPresentation.message(id: selectedMessageID) { selectedMessageSummary = message }
        else if selectedMessageID == nil || selectedMessageSummary?.id != selectedMessageID { selectedMessageID = listPresentation.messages.first?.id; selectedMessageSummary = listPresentation.message(id: selectedMessageID) }
    }
    private func selectMessage(_ message: MailMessageSummary) { selectedAccountID = message.accountID; selectedMailboxID = message.mailboxID; selectedMessageID = message.id; selectedMessageSummary = message; navigationTargetID = nil; navigationMessage = nil }
    private func legacyMatch(_ id: MailMessageID) -> MailMessageSummary? { let key = Self.normalizeIDForSearchIndex(id.rawValue); return presentation.messages.first { Self.normalizeIDForSearchIndex($0.id.rawValue) == key } }
    private static func messageID(from result: NativeSearchResult) -> MailMessageID? { let raw = result.externalID.trimmingCharacters(in: .whitespacesAndNewlines); guard !raw.isEmpty else { return nil }; let value = raw.hasPrefix("mail:") ? String(raw.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines) : raw; return value.isEmpty ? nil : MailMessageID(rawValue: value) }
    private func loadAndSelectMessageIfNeeded(_ id: MailMessageID) async {
        guard selectedMessageID == id else { return }
        if let message = presentation.message(id: id) ?? legacyMatch(id) { selectMessage(message); return }
        do {
            guard let detail = try await store?.message(id: id) else { let message = "这封邮件可能已从本地缓存移除，请重新同步邮箱。"; syncMessage = message; navigationMessage = message; navigationTargetID = nil; return }
            selectMessage(detail.summary); await reload(); if let message = presentation.message(id: id) { selectMessage(message) }; syncMessage = nil; navigationTargetID = nil; navigationMessage = nil
        } catch { let message = "无法打开这封邮件：\(error.localizedDescription)"; NSLog("[Connor.Mail] failed to load message: id=%@, error=%@", id.rawValue, error.localizedDescription); syncMessage = message; navigationMessage = message; navigationTargetID = nil }
    }
    private func fetchAndCacheBody(_ detail: MailMessageDetail) async throws -> MailMessageDetail {
        guard let store else { return detail }; guard let account = try await store.account(id: detail.summary.accountID) else { throw NSError(domain: "Connor.MailBody", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到邮件账户"]) }
        guard let uid = MailBodyOnDemandFetchPlanner.imapUID(for: detail) else { throw NSError(domain: "Connor.MailBody", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少邮件 UID"]) }
        let boxes = try await store.listMailboxes(accountID: detail.summary.accountID); let box = boxes.first { $0.id == detail.summary.mailboxID }
        let service = MailIMAPInitialSyncService(credentialStore: credentialStore, messageLimit: 0)
        guard let fetched = try await service.fetchMessageBody(account: account, uid: uid, messageID: detail.id, mailboxID: detail.summary.mailboxID, mailboxPath: box?.path ?? "INBOX", mailboxRole: box?.role ?? .inbox, snippet: detail.summary.snippet) else { throw NSError(domain: "Connor.MailBody", code: 3, userInfo: [NSLocalizedDescriptionKey: "服务器未返回可显示正文"]) }
        guard MailBodyOnDemandFetchPlanner.hasDisplayableBody(fetched) else { throw NSError(domain: "Connor.MailBody", code: 4, userInfo: [NSLocalizedDescriptionKey: "服务器返回的正文为空"]) }
        try await store.saveMessage(fetched); await reload(); return fetched
    }
    private func storedUIDs(accountID: MailAccountID, mailboxes: [MailMailbox], store: any MailStoreProtocol) async throws -> [MailMailboxID: Set<String>] { let remotes = mailboxes.map { RemoteIMAPMailbox(name: $0.name, path: $0.path, role: $0.role) }; let ids = try await store.allMessageIDs(); var result: [MailMailboxID:Set<String>] = [:]; for remote in remotes { let id = remote.mailboxID(accountID: accountID); let values = Set(ids.compactMap { remote.uid(fromMessageID: $0, accountID: accountID) }); if !values.isEmpty { result[id] = values } }; return result }
    private func startOwnedTask(_ operation: @escaping @MainActor () async -> Void) { let id = UUID(); ownedTasks[id] = Task { @MainActor [weak self] in await operation(); self?.ownedTasks[id] = nil } }
    private func reportSuccess() { errorMessage = nil; onEvent?(.operationSucceeded) }
    private func reportFailure(_ message: String) { errorMessage = message; onEvent?(.operationFailed(message)) }
}
