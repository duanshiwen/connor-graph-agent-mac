import Foundation
import ConnorGraphBase
import CryptoKit
import ConnorGraphCore
import ConnorGraphStore

public enum AppAccountSyncSignal {
    @TaskLocal public static var suppressLocalChange = false
    public static let localDataDidChange = Notification.Name("ConnorAccountSyncLocalDataDidChange")
    private final class MiniAppObserver: @unchecked Sendable {
        let token:NSObjectProtocol
        init(){token = NotificationCenter.default.addObserver(forName:BaseLocalChange.notification,object:nil,queue:nil){_ in AppAccountSyncSignal.postLocalDataDidChange()}}
    }
    private static let miniAppObserver = MiniAppObserver()
    public static func observeMiniAppChanges(){_ = miniAppObserver}

    static let projectionGenerationKey = "ConnorAccountSyncProjectionGeneration"

    public static func postLocalDataDidChange() {
        guard !suppressLocalChange else { return }
        // 后台写线程（导入、会话保存等）不应阻塞等待主线程上的观察者：
        // 主线程繁忙/卡在布局时，同步投递会让写路径在通知处永久等待。
        // 改为异步投递，观察者仍按注册的 queue(.main) 收到通知。
        DispatchQueue.main.async {
            let defaults = UserDefaults.standard
            defaults.set(defaults.integer(forKey: projectionGenerationKey) + 1, forKey: projectionGenerationKey)
            NotificationCenter.default.post(name: localDataDidChange, object: nil)
        }
    }
}

public struct ConnorPortableMessage: Codable, Sendable, Equatable {
    public var id: String
    public var role: String
    public var content: String
    public var createdAt: Int64
    public var status: String
}

public struct ConnorPortableSession: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var createdAt: Int64
    public var updatedAt: Int64
    public var archived: Bool
    public var labels: [String]
    public var messages: [ConnorPortableMessage]
    public var kind: String?

    public init(_ session: AgentSession) {
        id = session.id; title = session.title
        kind = session.governance.kind.rawValue
        createdAt = Int64(session.createdAt.timeIntervalSince1970 * 1_000)
        updatedAt = Int64(session.updatedAt.timeIntervalSince1970 * 1_000)
        archived = session.governance.isArchived
        labels = session.governance.labels.map(\.id)
        messages = session.messages.map {
            ConnorPortableMessage(id: $0.id, role: $0.role.rawValue, content: $0.content, createdAt: Int64($0.createdAt.timeIntervalSince1970 * 1_000), status: "complete")
        }
    }

    public func merging(into existing: AgentSession?) -> AgentSession {
        var governance = existing?.governance ?? .default
        governance.kind = kind.flatMap(AgentSessionKind.init(rawValue:)) ?? existing?.governance.kind ?? .chat
        governance.isArchived = archived
        governance.labels = labels.map(AgentSessionLabel.init(id:))
        let remote = AgentSession(
            id: id, title: title,
            messages: messages.compactMap { message in
                guard let role = AgentRole(rawValue: message.role) else { return nil }
                return AgentMessage(id: message.id, role: role, content: message.content, createdAt: Date(timeIntervalSince1970: Double(message.createdAt) / 1_000))
            },
            createdAt: Date(timeIntervalSince1970: Double(createdAt) / 1_000),
            updatedAt: Date(timeIntervalSince1970: Double(updatedAt) / 1_000),
            governance: governance,
            readState: existing?.readState ?? .initial(updatedAt: Date(timeIntervalSince1970: Double(updatedAt) / 1_000))
        )
        guard let existing else { return remote }
        // 合并同步按“最后更新者生效”（与 Android mergeSyncedSession 对齐）：
        // updatedAt 更新的记录决定标题、状态与归档；消息是追加式数据，
        // 两端按 id 去重后按时间排序合并，远端旧投影不会覆盖本机尚未上传的消息。
        let localIsNewer = existing.updatedAt > remote.updatedAt
        let preferred = localIsNewer ? existing : remote
        let secondary = localIsNewer ? remote : existing
        var merged = preferred
        var messagesByID: [String: AgentMessage] = [:]
        // 同 id 消息以“createdAt 较新的一侧”为准（与 Android mergeSyncedSession 对齐）：
        // 流式草稿与最终回复复用同一 id 时，最终文本（createdAt 更晚）会覆盖旧内容，
        // 而不是把“last-writer-wins 更旧一侧”的半条草稿保留下来。
        for message in preferred.messages + secondary.messages {
            if let existing = messagesByID[message.id] {
                if message.createdAt > existing.createdAt {
                    messagesByID[message.id] = message
                }
            } else {
                messagesByID[message.id] = message
            }
        }
        merged.messages = messagesByID.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            // 同一毫秒内的用户提问/助手回复按角色稳定排序（用户消息在前），
            // 避免用随机 UUID 决定顺序导致问答颠倒。
            if $0.role != $1.role { return $0.role == .user }
            return $0.id < $1.id
        }
        // 标签按“两端并集”合并：一方没有的标签直接补上（与 Android mergeSyncedSession 对齐），
        // 去重且保持顺序稳定；状态等冲突字段仍由最后更新者决定。
        var unionedLabels: [AgentSessionLabel] = []
        var seenLabelIDs = Set<String>()
        for label in preferred.governance.labels + secondary.governance.labels where !seenLabelIDs.contains(label.id) {
            seenLabelIDs.insert(label.id)
            unionedLabels.append(label)
        }
        merged.governance.labels = unionedLabels
        return merged
    }
}

public struct ConnorPortableProfile: Codable, Sendable, Equatable {
    public var memoryProfile: String
    public var installedKnowledgePackIds: Set<String>

    public init(memoryProfile: String, installedKnowledgePackIds: Set<String> = []) {
        self.memoryProfile = memoryProfile
        self.installedKnowledgePackIds = installedKnowledgePackIds
    }
}

/// RSS 订阅源跨端共享线格式：只含 id/feedURL/displayName/createdAt/updatedAt，
/// 分组、阅读状态、健康度等本机状态不参与账号同步。
public struct SyncRSSSubscription: Codable, Sendable, Equatable {
    public var id: String
    public var feedURL: String
    public var title: String
    public var createdAt: Int64
    public var updatedAt: Int64

    private enum CodingKeys: String, CodingKey { case id, feedURL, title, createdAt, updatedAt }
    private enum LegacyKeys: String, CodingKey { case feedUrl }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        if let url = try c.decodeIfPresent(String.self, forKey: .feedURL) { feedURL = url }
        else { feedURL = try decoder.container(keyedBy: LegacyKeys.self).decode(String.self, forKey: .feedUrl) }
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
    }

    public init(_ source: RSSSource) {
        id = source.id.rawValue
        feedURL = source.feedURL.absoluteString
        title = source.displayName
        createdAt = Int64(source.createdAt.timeIntervalSince1970 * 1_000)
        updatedAt = Int64(source.updatedAt.timeIntervalSince1970 * 1_000)
    }

    /// 合并回 RSSSource：优先保留本机源的分组/阅读状态等字段，只覆盖共享字段。
    static func makeSource(_ wire: SyncRSSSubscription, local: RSSSource?) -> RSSSource {
        if var source = local {
            if let url = URL(string: wire.feedURL) { source.feedURL = url }
            source.displayName = wire.title
            source.createdAt = Date(timeIntervalSince1970: Double(wire.createdAt) / 1_000)
            source.updatedAt = Date(timeIntervalSince1970: Double(wire.updatedAt) / 1_000)
            return source
        }
        let url = URL(string: wire.feedURL) ?? URL(string: "https://invalid.local")!
        return RSSSource(
            id: RSSSourceID(rawValue: wire.id),
            feedURL: url,
            displayName: wire.title,
            createdAt: Date(timeIntervalSince1970: Double(wire.createdAt) / 1_000),
            updatedAt: Date(timeIntervalSince1970: Double(wire.updatedAt) / 1_000)
        )
    }
}

/// 历史邮箱配置编解码（兼容测试用）；账号同步不再投影或应用 mail_accounts。
/// 密码等凭证不入库也不进同步（各端凭证库独立），邮件消息体更不参与账号同步。
public struct SyncMailAccount: Codable, Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var address: String
    public var username: String
    public var imapHost: String
    public var imapPort: Int
    public var imapSecurity: String
    public var smtpHost: String
    public var smtpPort: Int
    public var smtpSecurity: String
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(_ account: MailAccount) {
        id = account.id.rawValue
        displayName = account.displayName
        address = account.identities.first?.address.email ?? ""
        username = account.loginUsername
        imapHost = account.incoming?.host ?? ""
        imapPort = account.incoming?.port ?? 0
        imapSecurity = Self.securityWire(account.incoming?.security)
        smtpHost = account.outgoing?.host ?? ""
        smtpPort = account.outgoing?.port ?? 0
        smtpSecurity = Self.securityWire(account.outgoing?.security)
        createdAt = Int64(account.createdAt.timeIntervalSince1970 * 1_000)
        updatedAt = Int64(account.updatedAt.timeIntervalSince1970 * 1_000)
    }

    /// 合并回 MailAccount：优先保留本机 provider/凭证绑定/健康度等字段，只覆盖共享字段。
    static func makeAccount(_ wire: SyncMailAccount, local: MailAccount?) -> MailAccount {
        let displayName = wire.displayName
        let identity = MailIdentity(
            id: MailIdentityID(rawValue: "identity-\(wire.id)"),
            displayName: displayName,
            address: MailAddress(email: wire.address)
        )
        var incoming: MailServerEndpoint?
        if !wire.imapHost.isEmpty {
            incoming = MailServerEndpoint(host: wire.imapHost, port: wire.imapPort, security: security(from: wire.imapSecurity), protocolKind: .imap)
        }
        var outgoing: MailServerEndpoint?
        if !wire.smtpHost.isEmpty {
            outgoing = MailServerEndpoint(host: wire.smtpHost, port: wire.smtpPort, security: security(from: wire.smtpSecurity), protocolKind: .smtp)
        }
        let binding = local?.credentialBinding ?? AppMailCredentialStore.binding(
            accountID: MailAccountID(rawValue: wire.id), email: wire.address, authMode: .password
        )
        return MailAccount(
            id: MailAccountID(rawValue: wire.id),
            provider: local?.provider ?? .genericIMAPSMTP,
            displayName: displayName,
            identities: [identity],
            incoming: incoming,
            outgoing: outgoing,
            credentialBinding: binding,
            username: wire.username,
            health: local?.health ?? MailAccountHealth(status: .unknown, summary: "Synced from account settings"),
            createdAt: Date(timeIntervalSince1970: Double(wire.createdAt) / 1_000),
            updatedAt: Date(timeIntervalSince1970: Double(wire.updatedAt) / 1_000)
        )
    }

    private static func securityWire(_ security: MailConnectionSecurity?) -> String {
        switch security {
        case .tls: return "ssl"
        case .startTLS: return "starttls"
        case .some(.none): return "none"
        case nil: return "none"
        }
    }

    private static func security(from wire: String) -> MailConnectionSecurity {
        switch wire.lowercased() {
        case "ssl": return .tls
        case "starttls": return .startTLS
        default: return .none
        }
    }
}

/// AI 连接跨端共享线格式：camelCase JSON，updatedAt 为 epoch 毫秒。
/// apiKey 明文随 E2EE 信封同步（信封本身已 AES-256-GCM）；Codex/Copilot 订阅连接的
/// OAuth 凭据设备特定不同步，只共享连接定义、authMode 固定 oauth；本地模型占位哨兵
/// 「connor-local-model」视为空凭据不外传。
public struct SyncAIConnection: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var `protocol`: String
    public var baseURL: String
    public var models: [String]
    public var defaultModel: String
    public var apiKey: String
    public var authMode: String
    public var updatedAt: Int64

    private enum CodingKeys: String, CodingKey {
        case id, name, `protocol`
        case baseURL = "baseUrl"
        case models, defaultModel, apiKey, authMode, updatedAt
    }

    public init(
        id: String,
        name: String,
        protocol: String,
        baseURL: String,
        models: [String],
        defaultModel: String,
        apiKey: String,
        authMode: String,
        updatedAt: Int64
    ) {
        self.id = id
        self.name = name
        self.`protocol` = `protocol`
        self.baseURL = baseURL
        self.models = models
        self.defaultModel = defaultModel
        self.apiKey = apiKey
        self.authMode = authMode
        self.updatedAt = updatedAt
    }

    /// 从本端连接配置投影：connectionKind 决定规范 protocol（订阅连接固定 oauth 且不带凭据），
    /// 其余按 providerMode 映射（anthropic_compatible 同样映射 anthropic_messages）。
    public init(_ connection: AppLLMConnectionConfig, apiKey: String?, updatedAtMillis: Int64) {
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isSyncableKey = !trimmedKey.isEmpty && trimmedKey != AppLLMSettingsRepository.localModelAPIKeySentinel
        self.init(
            id: connection.id,
            name: connection.name,
            protocol: Self.protocolName(for: connection),
            baseURL: connection.baseURLString,
            models: connection.modelOptions,
            defaultModel: connection.effectiveModel,
            apiKey: isSyncableKey ? trimmedKey : "",
            authMode: Self.wireAuthMode(for: connection, hasAPIKey: isSyncableKey),
            updatedAt: updatedAtMillis
        )
    }

    /// 恢复本端连接配置：反向映射 providerMode/connectionKind（openai_chat→openai_compatible）；
    /// 本机独有元数据（extraHTTPHeaders 等）优先保留本地值，只覆盖跨端共享字段。
    public static func makeConnection(_ wire: SyncAIConnection, local: AppLLMConnectionConfig?) -> AppLLMConnectionConfig {
        let resolvedKind = Self.connectionKind(for: wire.protocol)
        return AppLLMConnectionConfig(
            id: wire.id,
            name: wire.name,
            providerMode: resolvedKind.providerMode,
            connectionKind: resolvedKind.connectionKind,
            baseURLString: wire.baseURL,
            model: wire.models.joined(separator: ","),
            selectedModel: wire.defaultModel,
            hasAPIKey: wire.authMode == Self.apiKeyAuthMode && !wire.apiKey.isEmpty,
            shouldFetchModelsList: local?.shouldFetchModelsList ?? true,
            extraHTTPHeaders: local?.extraHTTPHeaders ?? [:],
            explicitVisionSupport: local?.explicitVisionSupport,
            contextWindowTokens: local?.contextWindowTokens
        )
    }

    /// api_key 模式且携带非哨兵明文 Key 时返回可落库的 Key，否则返回 nil（不写凭据库）。
    var syncableAPIKey: String? {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard authMode == Self.apiKeyAuthMode,
              !trimmedKey.isEmpty,
              trimmedKey != AppLLMSettingsRepository.localModelAPIKeySentinel else { return nil }
        return trimmedKey
    }

    static let apiKeyAuthMode = "api_key"

    private static func protocolName(for connection: AppLLMConnectionConfig) -> String {
        switch connection.connectionKind {
        case .chatGPTCodex: return "chatgpt_codex"
        case .githubCopilot: return "github_copilot"
        case .anthropicCompatible: return "anthropic_messages"
        case .openAIResponses: return "openai_responses"
        case .openAICompatible: return "openai_chat"
        }
    }

    private static func wireAuthMode(for connection: AppLLMConnectionConfig, hasAPIKey: Bool) -> String {
        switch connection.connectionKind {
        case .chatGPTCodex, .githubCopilot:
            return "oauth"
        case .openAIResponses, .openAICompatible, .anthropicCompatible:
            return hasAPIKey ? apiKeyAuthMode : "none"
        }
    }

    private static func connectionKind(for wireProtocol: String) -> (providerMode: AppLLMProviderMode, connectionKind: AppLLMConnectionKind) {
        switch wireProtocol {
        case "openai_responses": return (.openAIResponses, .openAIResponses)
        case "anthropic_messages": return (.anthropicMessages, .anthropicCompatible)
        case "chatgpt_codex": return (.openAICompatible, .chatGPTCodex)
        case "github_copilot": return (.openAICompatible, .githubCopilot)
        default: return (.openAICompatible, .openAICompatible)
        }
    }
}

/// AI 连接记录线格式：settings 集合、recordId 「ai_connections」，整条记录按“后写者胜”合并。
public struct SyncAIConnections: Codable, Sendable, Equatable {
    public var connections: [SyncAIConnection]
    public var defaultConnectionId: String
    public var updatedAt: Int64

    public init(connections: [SyncAIConnection], defaultConnectionId: String, updatedAt: Int64) {
        self.connections = connections
        self.defaultConnectionId = defaultConnectionId
        self.updatedAt = updatedAt
    }
}

public struct AppAccountDataSyncResult: Sendable, Equatable {
    public var ledgerDeferred = false
    public var hasMoreHistory = false
    public var hasReceiveProgress = false
    /// A failed record must not back off unrelated pages that are still advancing.
    public var canContinueHistory: Bool { hasMoreHistory && hasReceiveProgress }
    public var failureMessage: String?
    public var appliedSessionChangeCount: Int
    public var appliedSettingsChangeCount: Int
    public var appliedGovernanceLabelChangeCount: Int
    public var appliedRSSChangeCount: Int
    public var appliedMailMessageChangeCount: Int
    public var miniAppsChanged = false
    public var pushedChangeCount: Int
    public var appliedSessionIDs: Set<String>

    public init(appliedSessionChangeCount: Int = 0, appliedSettingsChangeCount: Int = 0, appliedGovernanceLabelChangeCount: Int = 0, appliedRSSChangeCount: Int = 0, appliedMailMessageChangeCount: Int = 0, pushedChangeCount: Int = 0, appliedSessionIDs: Set<String> = []) {
        self.appliedSessionChangeCount = appliedSessionChangeCount
        self.appliedSettingsChangeCount = appliedSettingsChangeCount
        self.appliedGovernanceLabelChangeCount = appliedGovernanceLabelChangeCount
        self.appliedRSSChangeCount = appliedRSSChangeCount
        self.appliedMailMessageChangeCount = appliedMailMessageChangeCount
        self.pushedChangeCount = pushedChangeCount
        self.appliedSessionIDs = appliedSessionIDs
    }

    public var sessionsChanged: Bool { appliedSessionChangeCount > 0 || !appliedSessionIDs.isEmpty }
    public var settingsChanged: Bool { appliedSettingsChangeCount > 0 }
    public var governanceLabelsChanged: Bool { appliedGovernanceLabelChangeCount > 0 }
    public var rssChanged: Bool { appliedRSSChangeCount > 0 }
    public var mailMessagesChanged: Bool { appliedMailMessageChangeCount > 0 }
}

public actor AppAccountDataSyncCoordinator {
    /// 账号同步只承载这些集合；真人私聊/群聊及其消息由 IM 专用接口按需同步，
    /// 不得进入账号同步流。拉取时先过滤，避免历史残留的 IM 集合污染同步状态。
    private enum SyncCollection {
        static let sessions = "sessions"
        static let settings = "settings"
        static let memoryL0 = "memory_l0"
        static let memoryL0Spans = "memory_l0_spans"
        static let memoryL1 = "memory_l1"
        static let memoryL2 = "memory_l2"
        static let memoryL2Nodes = "memory_l2_nodes"
        static let memoryL3 = "memory_l3"
        static let memoryL4Entities = "memory_l4_entities"
        static let memoryL4Relations = "memory_l4_relations"
        static let governanceLabels = "governance_labels"
        static let rssSubscriptions = "rss_subscriptions"
        static let mailMessages = "mail_messages"
    }

    /// 记录级同步边界：sessions 全量同步；settings 同步运行时设置、人格、用户偏好与
    /// AI 连接（recordId ai_connections，连接定义 + API Key，OAuth 订阅连接只共享定义）；
    /// governance_labels 同步会话标签定义（名称/颜色/图标）；Memory OS 八类集合参与同步；L1 上送待处理捕获事件，由提取租约协调处理。
    /// rss_subscriptions 同步 RSS 订阅源（id/feedURL/displayName/createdAt/updatedAt），删除同样传播。
    /// 个人资料 settings|profile 不进同步状态机，拉取时不记录、不应用，
    /// 历史残留也不会再触发 tombstone。
    private func isSyncableRecord(_ collection: String, _ recordId: String) -> Bool {
        if AccountLedgerContract.collections.contains(collection) { return true }
        switch collection {
        case "base_apps": return true
        case SyncCollection.sessions, "notes": return true
        case SyncCollection.settings: return recordId == "personality" || recordId == "user_preferences" || recordId == "ai_connections"
        case SyncCollection.governanceLabels: return true
        case SyncCollection.rssSubscriptions: return true
        case SyncCollection.mailMessages: return true
        case SyncCollection.memoryL0, SyncCollection.memoryL0Spans, SyncCollection.memoryL1: return true
        case "memory_l2", "memory_l2_nodes", "memory_l3", "memory_l4_entities", "memory_l4_relations": return true
        default: return false
        }
    }

    private enum AppliedChangeKind { case session(String), settings, governanceLabels, rssSubscriptions, mailMessages }
    private struct RecordState: Codable, Equatable { var version: Int64; var hash: String; var deleted: Bool; var encrypted: Bool = false }
    private struct ProjectionQueue: Codable, Equatable {
        var storeID: String?
        var revision: Int64?
        var ids: [String] = []
        mutating func enqueue(storeID: String, revision: Int64, changed: [String]) {
            let old = self.storeID == storeID ? ids : []
            var seen: Set<String> = []
            ids = (changed + old).filter { seen.insert($0).inserted }
            self.storeID = storeID; self.revision = revision
        }
        var retryAfter: String?
        mutating func selected(limit: Int) -> [String] {
            if ids.count <= limit { return ids }
            // New changes retain half the budget. Rotate the historical half so
            // persistently bad rows cannot starve records between the two ends.
            let recent = Array(ids.prefix(limit / 2))
            let history = Array(ids.dropFirst(limit / 2))
            let start = retryAfter.flatMap { history.firstIndex(of: $0).map { ($0 + 1) % history.count } } ?? 0
            let older = Array((Array(history[start...]) + Array(history[..<start])).prefix(limit - recent.count))
            retryAfter = older.last
            return recent + older
        }
        mutating func finish(_ completed: Set<String>) { ids.removeAll { completed.contains($0) } }
    }

    private struct PersistedState: Codable, Equatable {
        var sessionQueue = ProjectionQueue()
        var memoryQueue = ProjectionQueue()
        var mailQueue = ProjectionQueue()
        var cursor: Int64 = 0
        var records: [String: RecordState] = [:]
        var pending: [String: ConnorSyncChange] = [:]
        var recordRepairs: Set<String> = []
        var recordRepairAfter: String?
        var pendingRetryAfter: String?
        var baseParts: [String: Data] = [:]
        var sessionParts: [String: ConnorJSONValue] = [:]
        var receivedSessions: [String: String] = [:]
        var legacyNoteSessions: [String: String] = [:]
        var dirtyKeys: Set<String> = []
        var mailStoreID: String?
        var mailRevision: Int64?
        var memoryStoreID: String?
        var memoryRevision: Int64?
        var repairVersion: Int = 0
        var snapshotAfterID: Int64 = 0
        var snapshotCursor: Int64?
        init() {}
        private enum CodingKeys: String, CodingKey { case sessionQueue, memoryQueue, mailQueue, baseParts, cursor, records, pending, recordRepairs, recordRepairAfter, pendingRetryAfter, sessionParts, receivedSessions, legacyNoteSessions, dirtyKeys, repairVersion, snapshotAfterID, snapshotCursor, memoryStoreID, memoryRevision, mailStoreID, mailRevision }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            sessionQueue = try values.decodeIfPresent(ProjectionQueue.self, forKey: .sessionQueue) ?? ProjectionQueue()
            memoryQueue = try values.decodeIfPresent(ProjectionQueue.self, forKey: .memoryQueue) ?? ProjectionQueue()
            mailQueue = try values.decodeIfPresent(ProjectionQueue.self, forKey: .mailQueue) ?? ProjectionQueue()
            cursor = try values.decodeIfPresent(Int64.self, forKey: .cursor) ?? 0
            records = try values.decodeIfPresent([String: RecordState].self, forKey: .records) ?? [:]
            pending = try values.decodeIfPresent([String: ConnorSyncChange].self, forKey: .pending) ?? [:]
            recordRepairs = try values.decodeIfPresent(Set<String>.self, forKey: .recordRepairs) ?? []
            recordRepairAfter = try values.decodeIfPresent(String.self, forKey: .recordRepairAfter)
            pendingRetryAfter = try values.decodeIfPresent(String.self, forKey: .pendingRetryAfter)
            baseParts = try values.decodeIfPresent([String: Data].self, forKey: .baseParts) ?? [:]
            dirtyKeys = try values.decodeIfPresent(Set<String>.self, forKey: .dirtyKeys) ?? []
            mailStoreID = try values.decodeIfPresent(String.self, forKey: .mailStoreID)
            mailRevision = try values.decodeIfPresent(Int64.self, forKey: .mailRevision)
            memoryStoreID = try values.decodeIfPresent(String.self, forKey: .memoryStoreID)
            memoryRevision = try values.decodeIfPresent(Int64.self, forKey: .memoryRevision)
            repairVersion = try values.decodeIfPresent(Int.self, forKey: .repairVersion) ?? 0
            legacyNoteSessions = try values.decodeIfPresent([String: String].self, forKey: .legacyNoteSessions) ?? [:]
            receivedSessions = try values.decodeIfPresent([String: String].self, forKey: .receivedSessions) ?? [:]
            sessionParts = try values.decodeIfPresent([String: ConnorJSONValue].self, forKey: .sessionParts) ?? [:]
            snapshotAfterID = try values.decodeIfPresent(Int64.self, forKey: .snapshotAfterID) ?? 0
            snapshotCursor = try values.decodeIfPresent(Int64.self, forKey: .snapshotCursor)
        }
    }

    private let sessions: AppChatSessionRepository
    private let settings: AppRuntimeSettingsRepository
    private let governance: AppSessionGovernanceConfigRepository?
    private let memory: SQLiteMemoryOSStore?
    private let rss: (any RSSSourceRepository)?
    private let mail: (any MailSourceRepository)?
    private let llm: AppLLMSettingsRepository?
    private var ledgerStores: [String: AccountLedgerStore] = [:]
    private func ledgerStore(account: String) throws -> AccountLedgerStore {
        if let value = ledgerStores[account] { return value }
        let url = settings.configDirectory.deletingLastPathComponent().appendingPathComponent("graph/account-ledger-v2.sqlite")
        let value = try AccountLedgerStore(url: url, owner: { account })
        value.onChanged = { NotificationCenter.default.post(name: AccountLedgerRuntime.didChange, object: nil) }
        ledgerStores[account] = value
        return value
    }
    private let miniAppDirectory: URL
    private let identity: AppUserIdentityStore
    private let onReceived: (@Sendable (AppAccountDataSyncResult) async -> Void)?
    private let defaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let checkpointEncoder = JSONEncoder()
    private var projectionFailures: Set<String> = []
    private var cachedCheckpoint: (key: String, data: Data, state: PersistedState)?

    public init(sessions: AppChatSessionRepository, settings: AppRuntimeSettingsRepository, governance: AppSessionGovernanceConfigRepository? = nil, memory: SQLiteMemoryOSStore?, rss: (any RSSSourceRepository)? = nil, mail: (any MailSourceRepository)? = nil, llm: AppLLMSettingsRepository? = nil, identity: AppUserIdentityStore, miniAppDirectory: URL? = nil, defaults: UserDefaults = .standard, onReceived: (@Sendable (AppAccountDataSyncResult) async -> Void)? = nil) {
        self.miniAppDirectory = miniAppDirectory ?? settings.configDirectory.deletingLastPathComponent().appendingPathComponent("artifacts/base",isDirectory:true)
        self.sessions = sessions; self.settings = settings; self.governance = governance; self.memory = memory; self.rss = rss; self.mail = mail; self.llm = llm; self.identity = identity; self.defaults = defaults; self.onReceived = onReceived
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    }

    private func consume(_ changes: [ConnorSyncChange], snapshot: Bool = false, cipher: AccountSyncPayloadCipher, account: String, userID: String, server: String, deviceID: String, state: inout PersistedState, syncResult: inout AppAccountDataSyncResult, appliedKeys: inout [String], capturedLocalChanges: inout Bool) async throws {
        try Task.checkCancellation()
        for change in changes where isSyncableRecord(change.collection, change.recordId) {
            try Task.checkCancellation()
            let key = recordKey(change.collection, change.recordId)
            if (state.pending[key]?.version ?? -1) > (change.version ?? 0) { continue }
            if let known = state.records[key], (change.version ?? 0) < known.version {
                state.pending.removeValue(forKey: key)
                continue
            }
            // Snapshot repair and incremental pull can overlap. Reapplying an
            // acknowledged root fires SQLite revision triggers again,
            // refilling the projection queue with work we have already finished.
            // Fragments must rebuild their cache; failures and explicit repairs retry.
            // Plaintext legacy baselines
            // must still be upgraded to the encrypted wire format.
            if !change.recordId.hasPrefix("csp_"),
               !(change.collection == "base_apps" && BaseAccountTransport.isPartID(change.recordId)),
               !state.recordRepairs.contains(key), let version = change.version,
               let known = state.records[key], known.version == version,
               known.encrypted, state.pending[key] == nil {
                continue
            }
            if change.collection == "sessions", let known = state.records[key], known.deleted {
                // Replaying an acknowledged tombstone must not undo a user's
                // local restore. Ordinary remote writes cannot revive it either.
                if !change.deleted && !change.restored {
                    state.pending.removeValue(forKey: key)
                    if (change.version ?? 0) > known.version,
                       let local = try sessions.loadSession(id: change.recordId), local.governance.deletedAt != nil {
                        // Repair a tombstone already overwritten by an older server.
                        // Keep the local deletion and publish it at the new revision.
                        state.records[key] = RecordState(version: change.version ?? 0, hash: known.hash, deleted: false, encrypted: known.encrypted)
                        state.dirtyKeys.insert(key)
                        appliedKeys.append(key)
                    }
                    continue
                }
                if change.deleted && (change.version ?? 0) == known.version {
                    state.pending.removeValue(forKey: key)
                    continue
                }
            }
            let tombstoneCollections: Set<String> = ["base_apps", "sessions", "notes", "memory_l0", "memory_l0_spans", "memory_l1", "memory_l2", "memory_l2_nodes", "memory_l3", "memory_l4_entities", "memory_l4_relations", "governance_labels", "rss_subscriptions"]
            guard !change.deleted || tombstoneCollections.contains(change.collection) || AccountLedgerContract.collections.contains(change.collection) else { continue }
            do {
                var clear = try decrypted(change, using: cipher)
                let transport = clear.change.payload
                if AccountLedgerContract.collections.contains(change.collection) {
                    guard let active = await identity.currentUser, String(active.id) == userID, await identity.accountSyncOrigin == server else { throw CancellationError() }
                    guard case .object(let payload) = clear.change.payload else { throw ConnorBackendAPIError.invalidResponse }
                    let ledger = try ledgerStore(account: account)
                    try ledger.applyRemote(collection: change.collection, id: change.recordId, value: payload, deleted: change.deleted, version: change.version ?? 0)
                    state.records[key] = RecordState(version: change.version ?? 0, hash: try payloadHash(clear.change.payload), deleted: change.deleted, encrypted: clear.encrypted)
                    state.pending.removeValue(forKey: key); state.dirtyKeys.remove(key); appliedKeys.append(key)
                    continue
                }
                if change.collection == "base_apps" {
                    guard let active = await identity.currentUser, String(active.id) == userID,await identity.accountSyncOrigin == server else { throw CancellationError() }
                    if change.deleted && BaseAccountTransport.isPartID(change.recordId) {
                        state.baseParts.removeValue(forKey:change.recordId)
                        state.records[key] = RecordState(version:change.version ?? 0,hash:"",deleted:true,encrypted:clear.encrypted)
                        state.pending.removeValue(forKey:key);state.dirtyKeys.remove(key);continue
                    }
                    if !change.deleted {
                        guard let complete = try BaseAccountTransport.resolve(id:change.recordId,payload:encoder.encode(transport),cache:&state.baseParts) else {
                            state.records[key] = RecordState(version:change.version ?? 0,hash:try payloadHash(transport),deleted:false,encrypted:clear.encrypted)
                            state.pending.removeValue(forKey:key);state.dirtyKeys.remove(key);continue
                        }
                        clear.change.payload = try decoder.decode(ConnorJSONValue.self,from:complete)
                    }
                    let apps = try BaseLibraryStore(directory:miniAppDirectory);defer{apps.close()}
                    if !change.deleted,try apps.pendingAccountDeletions(account)[change.recordId] != nil {
                        state.records[key] = RecordState(version:change.version ?? 0,hash:"",deleted:false,encrypted:clear.encrypted)
                        state.pending.removeValue(forKey:key);state.dirtyKeys.insert(key);continue
                    }
                    if change.deleted,try apps.appExists(change.recordId),try apps.isAccountRestore(change.recordId,account:account) {
                        state.records[key] = RecordState(version:change.version ?? 0,hash:"",deleted:true,encrypted:clear.encrypted)
                        state.pending.removeValue(forKey:key);state.dirtyKeys.insert(key);continue
                    }
                    if snapshot || change.sourceDeviceId != deviceID {
                        var expected:String? = nil
                        if try apps.appExists(change.recordId) {
                            expected = try BaseLibraryStore.snapshotFingerprint(apps.accountSnapshot(appID:change.recordId))
                            if state.dirtyKeys.contains(key) {
                                let remote = try JSONSerialization.jsonObject(with:encoder.encode(clear.change.payload)) as? [String:Any]
                                guard !change.deleted,let remote,try BaseLibraryStore.snapshotFingerprint(remote) == expected else {throw BaseError.internal("本机与云端小程序均有修改，已保留冲突版本")}
                            }
                        }
                        let value = change.deleted ? ["format":"connor-base-sync-v1","appID":change.recordId,"deleted":true] as [String:Any] : try JSONSerialization.jsonObject(with:encoder.encode(clear.change.payload)) as! [String:Any]
                        try AppAccountSyncSignal.$suppressLocalChange.withValue(true){try apps.applyAccountSnapshot(value,account:account,expectedFingerprint:expected)}
                        state.dirtyKeys.remove(key)
                        syncResult.miniAppsChanged = true
                    }
                    state.records[key] = RecordState(version:change.version ?? 0,hash:"",deleted:change.deleted,encrypted:clear.encrypted)
                    state.pending.removeValue(forKey:key);appliedKeys.append(key)
                    for id in try BaseAccountTransport.partIDs(encoder.encode(transport)) {state.baseParts.removeValue(forKey:id)}
                    continue
                }

                if (change.collection == "sessions" || change.collection == "mail_messages"), !change.deleted {
                    guard let resolved = try SessionChunks.resolve(id: change.recordId, payload: transport, parts: &state.sessionParts, mail: change.collection == "mail_messages") else {
                        state.records[key] = RecordState(version: change.version ?? 0, hash: try payloadHash(transport), deleted: false, encrypted: clear.encrypted)
                        state.pending.removeValue(forKey: key); state.dirtyKeys.remove(key)
                        continue
                    }
                    clear.change.payload = resolved
                    if let tag = SessionChunks.tag(transport) { state.receivedSessions[change.recordId] = tag }
                }
                if change.collection == "notes" {
                    if !change.deleted, case .object(let note) = clear.change.payload {
                        if case .string(let target) = note["sessionId"] { state.legacyNoteSessions[change.recordId] = target }
                        else { state.legacyNoteSessions[change.recordId] = change.recordId }
                    } else if change.deleted { clear.change.recordId = state.legacyNoteSessions[change.recordId] ?? change.recordId }
                }
                if change.collection == "settings", change.recordId == "ai_connections", !change.deleted, state.records[key] == nil, let llm {
                    let wire: SyncAIConnections = try decode(clear.change.payload)
                    let merged = try wire.mergingInitialLocal(llm.accountSyncProjection())
                    if merged != wire { clear.change.payload = try jsonValue(merged); state.dirtyKeys.insert(key) }
                }
                let allowRestore = change.restored && state.records[key]?.deleted == true
                if snapshot || change.sourceDeviceId != deviceID {
                    if let kind = try await AppAccountSyncSignal.$suppressLocalChange.withValue(true, operation: { try await apply(clear.change, allowSessionRestore: allowRestore) }) {
                        record(kind, in: &syncResult)
                    }
                }
                var baseline = state.dirtyKeys.contains(key) ? "" : (state.records[key]?.hash ?? "")
                if change.collection == "mail_messages", !change.deleted { baseline = try payloadHash(transport) }
                if change.collection.hasPrefix("memory_"), !change.deleted {
                    // Persist a canonical baseline now: this record's bounded local
                    // projection may not be selected until a later pass.
                    baseline = try canonicalMemoryHash(collection: change.collection, payload: clear.change.payload)
                }
                if change.collection == "sessions", !change.deleted {
                    let portable: ConnorPortableSession = try decode(clear.change.payload)
                    guard portable.id == change.recordId else { throw ConnorBackendAPIError.invalidResponse }
                    // Normalize only the server copy. The merged local copy may
                    // still contain messages that have never been uploaded.
                    baseline = try payloadHash(transport)
                }
                if change.deleted { state.dirtyKeys.remove(key) }
                state.records[key] = RecordState(version: change.version ?? 0, hash: baseline, deleted: change.deleted, encrypted: clear.encrypted)
                state.pending.removeValue(forKey: key)
                appliedKeys.append(key)
            } catch {
                if error is CancellationError {throw error}
                try Task.checkCancellation()
                // Keep the encrypted record durable; its dependencies are fetched
                // by ID on retry. A local failure never resets account history.
                if (state.pending[key]?.version ?? -1) <= (change.version ?? 0) { state.pending[key] = change }
                AppPerformanceLog.chatTurnLogger.warning("account.sync.apply-deferred collection=\(change.collection, privacy: .public) error=\(String(describing: error), privacy: .public)")
            }
        }
    }


    public func miniAppConflicts() async throws -> [BaseAccountConflict] {
        await AccountSyncPassGate.shared.acquire();defer{Task{await AccountSyncPassGate.shared.release()}}
        guard let user = await identity.currentUser else {return []}
        let account = AccountSyncScope.key(server:await identity.accountSyncOrigin,userID:String(user.id))
        let state = try loadState(key:"ConnorAccountSyncState.\(account)")
        defer{cachedCheckpoint = nil}
        let apps = try BaseLibraryStore(directory:miniAppDirectory);defer{apps.close()}
        return try state.pending.values.filter{$0.collection == "base_apps" && !BaseAccountTransport.isPartID($0.recordId)}.map{change in
            BaseAccountConflict(accountID:account,appID:change.recordId,remoteVersion:change.version ?? 0,remoteDeleted:change.deleted,localFingerprint:try apps.appExists(change.recordId) ? BaseLibraryStore.snapshotFingerprint(apps.accountSnapshot(appID:change.recordId)) : nil)
        }
    }
    @discardableResult public func resolveMiniAppConflict(_ reviewed:BaseAccountConflict,keepLocal:Bool) async throws -> URL {
        await AccountSyncPassGate.shared.acquire();defer{Task{await AccountSyncPassGate.shared.release()}}
        guard let user = await identity.currentUser else {throw BaseError.internal("请先登录")}
        let server = await identity.accountSyncOrigin
        let account = AccountSyncScope.key(server:server,userID:String(user.id))
        guard account == reviewed.accountID else {throw BaseError.internal("账号或服务器已变化，请刷新冲突列表")}
        let cipher = try await AccountSyncPayloadCipher(keyData:identity.accountSyncKey(userID:String(user.id)))
        guard let active = await identity.currentUser,active.id == user.id,await identity.accountSyncOrigin == server else {throw CancellationError()}
        let stateKey = "ConnorAccountSyncState.\(account)"
        var state = try loadState(key:stateKey);defer{cachedCheckpoint = nil}
        let key = recordKey("base_apps",reviewed.appID)
        guard let remote = state.pending[key],(remote.version ?? 0) == reviewed.remoteVersion else {throw BaseError.internal("云端版本已变化，请刷新后重新选择")}
        let apps = try BaseLibraryStore(directory:miniAppDirectory);defer{apps.close()}
        let local = try apps.appExists(reviewed.appID) ? apps.accountSnapshot(appID:reviewed.appID) : nil
        let fingerprint = try local.map{try BaseLibraryStore.snapshotFingerprint($0)}
        guard fingerprint == reviewed.localFingerprint else {throw BaseError.internal("本机内容已变化，请刷新后重新选择")}
        if keepLocal && local == nil {throw BaseError.internal("本机没有可保留的版本，请采用云端版本")}
        let clear = try cipher.decrypt(remote.payload,collection:"base_apps",recordID:reviewed.appID).payload
        let snapshot:[String:Any]
        if remote.deleted {snapshot = ["format":"connor-base-sync-v1","appID":reviewed.appID,"deleted":true]}
        else {
            guard let bytes = try BaseAccountTransport.resolve(id:reviewed.appID,payload:encoder.encode(clear),cache:&state.baseParts),let value = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else {throw BaseError.internal("同步包尚未完整，请先重新同步")}
            snapshot = value
        }
        let archive = try JSONSerialization.data(withJSONObject:["local":local.map{$0 as Any} ?? NSNull(),"remote":snapshot,"remoteVersion":reviewed.remoteVersion],options:[.sortedKeys])
        let sealed = try cipher.encrypt(decoder.decode(ConnorJSONValue.self,from:archive),collection:"base_apps",recordID:reviewed.appID)
        let folder = settings.configDirectory.appendingPathComponent("base-sync-conflicts/\(account)",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let url = folder.appendingPathComponent("\(reviewed.appID)-\(UUID().uuidString).json")
        let envelope:ConnorJSONValue = .object(["collection":.string("base_apps"),"recordID":.string(reviewed.appID),"payload":sealed])
        try encoder.encode(envelope).write(to:url,options:.atomic)
        if keepLocal {
            if remote.deleted {try apps.requestAccountRestore(reviewed.appID,account:account)}
            state.dirtyKeys.insert(key)
        }else {
            try AppAccountSyncSignal.$suppressLocalChange.withValue(true){try apps.applyAccountSnapshot(snapshot,account:account,expectedFingerprint:fingerprint)}
            state.dirtyKeys.remove(key)
        }
        var baseline = ""
        if !keepLocal && !remote.deleted {
            let data = try JSONSerialization.data(withJSONObject:apps.accountSnapshot(appID:reviewed.appID),options:[.sortedKeys,.withoutEscapingSlashes])
            let root = try BaseAccountTransport.project(appID:reviewed.appID,snapshot:data)[reviewed.appID]!
            baseline = try payloadHash(decoder.decode(ConnorJSONValue.self,from:root))
        }
        state.records[key] = RecordState(version:reviewed.remoteVersion,hash:baseline,deleted:remote.deleted,encrypted:true)
        state.pending.removeValue(forKey:key)
        try saveState(state,key:stateKey)
        AppAccountSyncSignal.postLocalDataDidChange()
        return url
    }

    /// Explicit deletions must not wait behind snapshot repair, full projections or
    /// unrelated uploads. Checkpoint each acknowledged batch before continuing.
    private func pushSessionDeletions(cipher: AccountSyncPayloadCipher, userID: String, server: String,
                                      state: inout PersistedState, stateKey: String,
                                      result: inout AppAccountDataSyncResult) async throws {
        let deletions = try sessions.loadDeletedSessionMetadata().filter {
            $0.governance.deletedAt != nil && state.records[recordKey(SyncCollection.sessions, $0.id)]?.deleted != true
        }
        for page in deletions.chunked(into: 200) {
            try Task.checkCancellation()
            let changes = try page.compactMap { session -> ConnorSyncChange? in
                guard let deletedAt = session.governance.deletedAt else { return nil }
                let key = recordKey(SyncCollection.sessions, session.id)
                return try ConnorSyncChange(collection: SyncCollection.sessions, recordId: session.id,
                    baseVersion: state.records[key]?.version ?? 0,
                    payload: cipher.encrypt(jsonValue(SyncTombstone(updatedAt: Int64(deletedAt.timeIntervalSince1970 * 1_000))),
                                            collection: SyncCollection.sessions, recordID: session.id), deleted: true)
            }
            guard let user = await identity.currentUser, String(user.id) == userID,
                  await identity.accountSyncOrigin == server else { throw CancellationError() }
            let receipts = try await identity.pushSyncChanges(changes)
            guard let user = await identity.currentUser, String(user.id) == userID,
                  await identity.accountSyncOrigin == server else { throw CancellationError() }
            for change in changes {
                guard let receipt = receipts.first(where: { $0.mutationId == change.mutationId }),
                      receipt.applied, let version = receipt.version else { continue }
                let key = recordKey(change.collection, change.recordId)
                let clear = try cipher.decrypt(change.payload, collection: change.collection, recordID: change.recordId)
                state.records[key] = RecordState(version: version, hash: try payloadHash(clear.payload), deleted: true, encrypted: true)
                state.dirtyKeys.remove(key)
                if (state.pending[key]?.version ?? 0) <= version { state.pending.removeValue(forKey: key) }
                result.pushedChangeCount += 1
            }
            try saveState(state, key: stateKey)
        }
    }

    private func upload(_ projected: [String: ConnorJSONValue], liveMemoryKeys: Set<String>,
                        appliedKeys: [String], cipher: AccountSyncPayloadCipher,
                        accountScope: String, userID: UInt, serverScope: String,
                        state: inout PersistedState, stateKey: String,
                        syncResult: inout AppAccountDataSyncResult, includeDeletions: Bool = true, deleteKeys: Set<String> = []) async throws -> Set<String> {
        var deferredUploadKeys: Set<String> = []
        // Cache only within this snapshot. Incoming or concurrent local writes must
        // still be compared against fresh projections on the next pass.
        var projectedHashes: [String: String] = [:]
        func projectedHash(_ key: String, _ payload: ConnorJSONValue) throws -> String {
            if let hash = projectedHashes[key] { return hash }
            let hash = try payloadHash(payload)
            projectedHashes[key] = hash
            return hash
        }
        let deletedSessions = includeDeletions ? try sessions.loadDeletedSessionMetadata() : []
        // 状态哈希回填为“本地重新编码后的投影”哈希，而不是远端载荷哈希：
        // 两端编码（键序/日期格式/可选字段）不同，若保存远端载荷哈希，下一次投影
        // 比较必然不相等，会把刚收到的记录又推回去，形成两端无限互推。
        for key in appliedKeys {
            guard !key.hasPrefix("sessions|") && !key.hasPrefix("mail_messages|"), !state.dirtyKeys.contains(key) else { continue }
            guard var record = state.records[key], let payload = projected[key] else { continue }
            record.hash = try projectedHash(key, payload)
            state.records[key] = record
        }
        var mutations: [ConnorSyncChange] = []
        let pendingSessionDeleteKeys = Set(deletedSessions.map { recordKey(SyncCollection.sessions, $0.id) })
        for (key, payload) in projected {
            guard state.pending[key] == nil else { continue }
            if key.hasPrefix("base_apps|"),case .object(let root) = payload,case .object(let part) = root["_connorBaseChunk"],case .string(let parent) = part["appID"],let projectedRoot = projected[recordKey("base_apps",parent)],let known = state.records[recordKey("base_apps",parent)],known.encrypted,!known.deleted,known.hash == (try payloadHash(projectedRoot)) {state.dirtyKeys.remove(key);continue}

            if key.hasPrefix("mail_messages|"), let parent = SessionChunks.parent(payload), let root = projected[recordKey("mail_messages", parent)], let tag = SessionChunks.tag(root), state.records[recordKey("mail_messages", parent)]?.hash == tag { continue }
            if let parent = SessionChunks.parent(payload), let root = projected[recordKey("sessions", parent)],
               let tag = SessionChunks.tag(root), state.receivedSessions[parent] == tag, state.records[recordKey("sessions", parent)]?.hash == tag { continue }
            guard !pendingSessionDeleteKeys.contains(key) else { continue }
            try Task.checkCancellation()
            if state.records[key]?.hash == (try projectedHash(key, payload)), state.records[key]?.encrypted == true {
                state.dirtyKeys.remove(key)
                continue
            }
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let encrypted = try cipher.encrypt(payload, collection: parts[0], recordID: parts[1])
            // 超过 1 MiB 的记录跳过不推（后端对整批中的超限条目同样只跳过、不报错），
            // 避免一条超大载荷永久阻塞该账号所有设备的同步。
            guard try encoder.encode(encrypted).count <= 1_048_576 else {
                AppPerformanceLog.chatTurnLogger.warning("account.sync.payload-too-large collection=\(parts[0], privacy: .public) record=\(parts[1], privacy: .public)")
                state.dirtyKeys.insert(key)
                deferredUploadKeys.insert(key)
                continue
            }
            mutations.append(try ConnorSyncChange(collection: parts[0], recordId: parts[1], baseVersion: state.records[key]?.version ?? 0, payload: encrypted, restore: (parts[0] == SyncCollection.sessions && state.records[key]?.deleted == true) || (parts[0] == "base_apps" && (try BaseLibraryStore(directory:miniAppDirectory).isAccountRestore(parts[1],account:accountScope)))))
        }
        for key in deleteKeys where state.records[key] != nil && state.records[key]?.deleted != true && state.pending[key] == nil {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            mutations.append(try ConnorSyncChange(collection: parts[0], recordId: parts[1], baseVersion: state.records[key]?.version ?? 0,
                payload: cipher.encrypt(jsonValue(SyncTombstone(updatedAt: Int64(Date().timeIntervalSince1970 * 1_000))),
                                        collection: parts[0], recordID: parts[1]), deleted: true))
        }
        // L0/L1/标签按“最新操作优先”：本地已删除且此前同步过的记录回推 tombstone（载荷带删除时间）。
        // 集合级防护：本机该集合投影完全为空时不回推 tombstone——空列表更可能是本地数据
        // 丢失/列表被清空，而不是“删光了全部”，避免一台空设备把其它端的数据也清掉。
        // 会话与 RSS 订阅源不走这里：它们使用显式、持久化的删除标记，见下方单独逻辑。
        let nowMillis = Int64(Date().timeIntervalSince1970 * 1_000)
        let tombstonePrefixes = includeDeletions ? ["memory_l0|", "memory_l0_spans|", "memory_l1|", "governance_labels|"] : []
        var projectedCollections = Set(projected.keys.map { String($0.split(separator: "|", maxSplits: 1)[0]) })
        projectedCollections.formUnion(liveMemoryKeys.map { String($0.split(separator: "|", maxSplits: 1)[0]) })
        for key in state.records.keys where tombstonePrefixes.contains(where: { key.hasPrefix($0) }) {
            guard state.pending[key] == nil else { continue }
            guard state.records[key]?.deleted != true, projected[key] == nil, !liveMemoryKeys.contains(key) else { continue }
            let collection = String(key.split(separator: "|", maxSplits: 1)[0])
            guard projectedCollections.contains(collection) else { continue }
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let tombstone = SyncTombstone(updatedAt: nowMillis)
            mutations.append(try ConnorSyncChange(
                collection: parts[0],
                recordId: parts[1],
                baseVersion: state.records[key]?.version ?? 0,
                payload: cipher.encrypt(jsonValue(tombstone), collection: parts[0], recordID: parts[1]),
                deleted: true
            ))
        }
        // 会话软删除行本身就是显式删除标记。它不依赖集合中仍有其它投影，因此删除
        // 最后一个会话也会上传 tombstone；删除时间保持为用户实际操作时间。
        for session in deletedSessions where includeDeletions {
            let key = recordKey(SyncCollection.sessions, session.id)
            guard state.pending[key] == nil else { continue }
            guard state.records[key]?.deleted != true,
                  let deletedAt = session.governance.deletedAt else { continue }
            let deletedAtMillis = Int64(deletedAt.timeIntervalSince1970 * 1_000)
            let tombstone = SyncTombstone(updatedAt: deletedAtMillis)
            mutations.append(try ConnorSyncChange(
                collection: SyncCollection.sessions,
                recordId: session.id,
                baseVersion: state.records[key]?.version ?? 0,
                payload: cipher.encrypt(jsonValue(tombstone), collection: SyncCollection.sessions, recordID: session.id),
                deleted: true
            ))
        }
        // RSS 订阅源：只对“本机显式删除”（用户在 RSS 列表里删除）回推 tombstone，
        // 删除时间取标记时间而不是当前时间。本地列表被清空/文件丢失时不产生标记，
        // 因此不会把“我这边空了”当成“全都删了”传播到其它设备。

        for record in try ledgerStore(account: accountScope).syncRecords() where includeDeletions && record.deleted {
            let key = recordKey(record.collection, record.id)
            guard state.pending[key] == nil, state.records[key]?.deleted != true else { continue }
            mutations.append(try ConnorSyncChange(collection: record.collection, recordId: record.id, baseVersion: state.records[key]?.version ?? 0, payload: cipher.encrypt(.object(record.value), collection: record.collection, recordID: record.id), deleted: true))
        }
        let baseApps = try BaseLibraryStore(directory:miniAppDirectory);defer{baseApps.close()}
        for (id,deletedAt) in try baseApps.pendingAccountDeletions(accountScope) where includeDeletions {
            let key = recordKey("base_apps",id)
            guard state.pending[key] == nil else {continue}
            if state.records[key]?.deleted == true {try baseApps.acknowledgeAccountIntent(id,account:accountScope);continue}
            mutations.append(try ConnorSyncChange(collection:"base_apps",recordId:id,baseVersion:state.records[key]?.version ?? 0,payload:cipher.encrypt(jsonValue(SyncTombstone(updatedAt:deletedAt)),collection:"base_apps",recordID:id),deleted:true))
        }
var rssTombstoneKeys: [String: RSSSourceID] = [:]
        if includeDeletions, let rss {
            for (sourceID, deletedAt) in try await rss.pendingDeletes() {
                let key = recordKey(SyncCollection.rssSubscriptions, sourceID.rawValue)
                guard state.pending[key] == nil else { continue }
                guard state.records[key]?.deleted != true else {
                    try? await rss.clearPendingDelete(id: sourceID)
                    continue
                }
                // 删除后又重新订阅（同 URL 同 id）→ 本地已恢复，撤消待回推删除。
                guard projected[key] == nil else {
                    try? await rss.clearPendingDelete(id: sourceID)
                    continue
                }
                let tombstone = SyncTombstone(updatedAt: deletedAt)
                mutations.append(try ConnorSyncChange(
                    collection: SyncCollection.rssSubscriptions,
                    recordId: sourceID.rawValue,
                    baseVersion: state.records[key]?.version ?? 0,
                    payload: cipher.encrypt(jsonValue(tombstone), collection: SyncCollection.rssSubscriptions, recordID: sourceID.rawValue),
                    deleted: true
                ))
                rssTombstoneKeys[key] = sourceID
            }
        }

        for (key, deletedAt) in try AccountSyncLocalDeletions(directory: settings.configDirectory).pending() where includeDeletions {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0] == "governance_labels" else { continue }
            mutations.removeAll { $0.collection == parts[0] && $0.recordId == parts[1] }
            mutations.append(try ConnorSyncChange(collection: parts[0], recordId: parts[1], baseVersion: state.records[key]?.version ?? 0,
                payload: cipher.encrypt(jsonValue(SyncTombstone(updatedAt: deletedAt)), collection: parts[0], recordID: parts[1]), deleted: true))
        }
        // Never publish ledger edits or tombstones without a successful baseline read.
        if syncResult.ledgerDeferred {
            mutations.removeAll { AccountLedgerContract.collections.contains($0.collection) }
        }
        for index in mutations.indices where AccountLedgerContract.collections.contains(mutations[index].collection) {
            let mutation = mutations[index]
            let clear = try cipher.decrypt(mutation.payload, collection: mutation.collection, recordID: mutation.recordId)
            mutations[index].ledgerNotice = try AccountLedgerNoticeSyncGuard.build(collection: mutation.collection,id: mutation.recordId,clear: clear.payload)
        }
        var batches: [[ConnorSyncChange]] = []; var batch: [ConnorSyncChange] = []; var batchBytes = 0
        let sortedMutations = mutations.filter { mutation in
            guard let payload = projected[recordKey(mutation.collection, mutation.recordId)] else { return false }
            return mutation.collection == "base_apps" && BaseAccountTransport.isPartID(mutation.recordId) || SessionChunks.parent(payload) != nil
        }
        let partIDs = Set(sortedMutations.map(\.mutationId))
        for mutation in sortedMutations + mutations.filter({ !partIDs.contains($0.mutationId) }) {
            let size = try encoder.encode(mutation).count
            if !batch.isEmpty && (batch.count >= 200 || batchBytes + size > 900 * 1024 || partIDs.contains(batch[0].mutationId) != partIDs.contains(mutation.mutationId)) { batches.append(batch); batch = []; batchBytes = 0 }
            batch.append(mutation); batchBytes += size
        }
        if !batch.isEmpty { batches.append(batch) }
        for proposed in batches {
            try Task.checkCancellation()
            var batch: [ConnorSyncChange] = []
            for mutation in proposed {
                let key = recordKey(mutation.collection, mutation.recordId)
                if mutation.collection == "base_apps",!mutation.deleted,let root = projected[key] {
                    var missing = false
                    for id in try BaseAccountTransport.partIDs(encoder.encode(root)) {
                        let partKey = recordKey("base_apps",id)
                        guard let part = projected[partKey],let known = state.records[partKey],known.encrypted,!known.deleted,known.hash == (try payloadHash(part)) else {missing = true;break}
                    }
                    if missing {state.dirtyKeys.insert(key);deferredUploadKeys.insert(key);continue}
                }
                if !mutation.deleted, let payload = projected[key],
                   (mutation.collection == SyncCollection.mailMessages || mutation.collection == SyncCollection.sessions), case .object(let root) = payload,
                   case .object(let manifest) = root[SessionChunks.manifestKey],
                   case .array(let parts) = manifest["parts"] {
                    var incomplete = false
                    for part in parts {
                        guard case .string(let id) = part else { incomplete = true; break }
                        let partKey = recordKey(mutation.collection, id)
                        guard let payload = projected[partKey], let receipt = state.records[partKey], receipt.encrypted else {
                            incomplete = true
                            break
                        }
                        let hash = try projectedHash(partKey, payload)
                        if receipt.deleted || receipt.hash != hash { incomplete = true; break }
                    }
                    if incomplete {
                        state.dirtyKeys.insert(key)
                        deferredUploadKeys.insert(key)
                        continue
                    }
                }
                batch.append(mutation)
            }
            guard !batch.isEmpty else { continue }
            guard let active = await identity.currentUser,String(active.id) == String(userID),await identity.accountSyncOrigin == serverScope else {throw CancellationError()}
            let results = try await identity.pushSyncChanges(batch)
            guard let activeAfter = await identity.currentUser,String(activeAfter.id) == String(userID),await identity.accountSyncOrigin == serverScope else {throw CancellationError()}
            for mutation in batch {
                guard let pushResult = results.first(where: { $0.mutationId == mutation.mutationId }), pushResult.applied else {
                    let key = recordKey(mutation.collection, mutation.recordId)
                    state.dirtyKeys.insert(key)
                    deferredUploadKeys.insert(key)
                    if results.contains(where: { $0.mutationId == mutation.mutationId && $0.version != nil }) {
                        state.recordRepairs.insert(key)
                    }
                    continue
                }
                let clear = try cipher.decrypt(mutation.payload, collection: mutation.collection, recordID: mutation.recordId)
                try AccountLedgerNoticeSyncGuard.validateReceived(collection: mutation.collection,id: mutation.recordId,clear: clear.payload,header: mutation.ledgerNotice)
                let key = recordKey(mutation.collection, mutation.recordId)
                state.records[key] = RecordState(version: pushResult.version ?? (mutation.baseVersion ?? 0) + 1, hash: try projectedHashes[key] ?? payloadHash(clear.payload), deleted: mutation.deleted, encrypted: true)
                state.dirtyKeys.remove(key)
                state.recordRepairs.remove(key)
                if AccountLedgerContract.collections.contains(mutation.collection), case .object(let payload) = clear.payload {
                    try ledgerStore(account: accountScope).acknowledge(collection: mutation.collection, id: mutation.recordId, revisionID: AccountLedgerContract.text(payload, "revisionId"))
                }
                if mutation.collection == "base_apps",!BaseAccountTransport.isPartID(mutation.recordId) {try baseApps.acknowledgeAccountIntent(mutation.recordId,account:accountScope)}
                if mutation.deleted {
                    try AccountSyncLocalDeletions(directory: settings.configDirectory).clear(key)
                }
                syncResult.pushedChangeCount += 1
                if let sourceID = rssTombstoneKeys[recordKey(mutation.collection, mutation.recordId)] {
                    try? await rss?.clearPendingDelete(id: sourceID)
                }
            }
            try saveState(state, key: stateKey)
        }
        return deferredUploadKeys.union(projectionFailures)
    }

    private func mergeCurrentRecords(_ keys: [ConnorSyncRecordKey], local: [String: ConnorJSONValue],
                                     cipher: AccountSyncPayloadCipher, account: String, userID: UInt,
                                     server: String, deviceID: String, state: inout PersistedState,
                                     syncResult: inout AppAccountDataSyncResult, appliedKeys: inout [String],
                                     capturedLocalChanges: inout Bool) async throws {
        for page in keys.chunked(into: 200) {
            let ledger = page.filter { AccountLedgerContract.collections.contains($0.collection) }
            let ordinary = page.filter { !AccountLedgerContract.collections.contains($0.collection) }
            var rows: [ConnorSyncChange] = []
            if !ordinary.isEmpty { rows = try await identity.currentSyncRecords(ordinary) }
            if !ledger.isEmpty, !syncResult.ledgerDeferred {
                do {
                    rows += try await identity.currentSyncRecords(ledger)
                } catch ConnorBackendAPIError.server(status: 400, message: _) {
                    // Older deployments reject finance collections. Retry on the next pass.
                    syncResult.ledgerDeferred = true
                    AppPerformanceLog.chatTurnLogger.warning("account.sync.ledger-deferred status=400")
                }
            }
            let current = rows.filter { change in
                let key = recordKey(change.collection, change.recordId)
                guard state.pending[key] == nil, !state.recordRepairs.contains(key), let known = state.records[key], known.encrypted else { return true }
                return known.version != change.version
            }
            for change in current {
                let key = recordKey(change.collection, change.recordId)
                if let payload = local[key], state.records[key]?.hash != (try payloadHash(payload)) { state.dirtyKeys.insert(key) }
            }
            try await consumeWithDependencies(current, cipher: cipher, account: account, userID: String(userID), server: server,
                deviceID: deviceID, state: &state, syncResult: &syncResult, appliedKeys: &appliedKeys, capturedLocalChanges: &capturedLocalChanges)
            for change in current {
                let key = recordKey(change.collection, change.recordId)
                if state.pending[key] == nil, state.records[key]?.version == change.version { state.recordRepairs.remove(key) }
            }
        }
    }

    private func retryBatch(_ keys: Set<String>, after: String?) -> [String] {
        let sorted = keys.sorted()
        guard !sorted.isEmpty else { return [] }
        let start = after.flatMap { last in sorted.firstIndex { $0 > last } } ?? 0
        return Array((Array(sorted[start...]) + Array(sorted[..<start])).prefix(200))
    }

    private func consumeWithDependencies(_ changes: [ConnorSyncChange], cipher: AccountSyncPayloadCipher,
                                         account: String, userID: String, server: String, deviceID: String,
                                         state: inout PersistedState, syncResult: inout AppAccountDataSyncResult,
                                         appliedKeys: inout [String], capturedLocalChanges: inout Bool) async throws {
        // Dependencies may sit behind the incremental cursor. Fetch exactly
        // the IDs declared by these manifests, including pending receives.
        var dependencies: [String: ConnorSyncRecordKey] = [:]
        for change in changes where !change.deleted {
            guard let clear = try? cipher.decrypt(change.payload, collection: change.collection, recordID: change.recordId).payload else { continue }
            if case .object(let root) = clear, case .object(let manifest) = root[SessionChunks.manifestKey], case .array(let parts) = manifest["parts"], parts.count <= SessionChunks.maxParts {
                for part in parts {
                    if case .string(let id) = part { dependencies[recordKey(change.collection, id)] = ConnorSyncRecordKey(collection: change.collection, recordId: id) }
                }
            }
            if change.collection == "base_apps" {
                if let ids = try? BaseAccountTransport.partIDs(encoder.encode(clear)), ids.count <= BaseAccountTransport.maxParts {
                    for id in ids { dependencies[recordKey("base_apps", id)] = ConnorSyncRecordKey(collection: "base_apps", recordId: id) }
                }
            }
        }
        for parts in dependencies.keys.sorted().compactMap({ dependencies[$0] }).chunked(into: 200) {
            try await consume(identity.currentSyncRecords(parts), snapshot: true, cipher: cipher, account: account,
                userID: userID, server: server, deviceID: deviceID, state: &state,
                syncResult: &syncResult, appliedKeys: &appliedKeys, capturedLocalChanges: &capturedLocalChanges)
        }
        try await consume(changes, snapshot: true, cipher: cipher, account: account, userID: userID, server: server,
            deviceID: deviceID, state: &state, syncResult: &syncResult, appliedKeys: &appliedKeys, capturedLocalChanges: &capturedLocalChanges)
    }

    public func reconcile() async throws -> AppAccountDataSyncResult {
        let reminderRuntime = AccountLedgerRuntime.existing(applicationSupportDirectory: settings.configDirectory.deletingLastPathComponent())
        let reminderContext = reminderRuntime?.contextStamp
        let reminderAuthGeneration = await identity.authenticationGeneration
        await AccountSyncPassGate.shared.acquire()
        defer { Task { await AccountSyncPassGate.shared.release() } }
        try Task.checkCancellation()
        guard let userID = await identity.currentUser?.id else { return AppAccountDataSyncResult() }
        let server = await identity.accountSyncOrigin
        let account = AccountSyncScope.key(server: server, userID: String(userID))
        let cipher = try await AccountSyncPayloadCipher(keyData: identity.accountSyncKey(userID: String(userID)))
        let deviceID = await identity.syncDeviceID
        try await identity.registerSyncDevice()
        let stateKey = "ConnorAccountSyncState.\(account)"
        var state = try loadState(key: stateKey)
        defer { cachedCheckpoint = nil }
        state.records = state.records.filter { !$0.key.hasPrefix("mail_accounts|") }
        state.pending = state.pending.filter { !$0.key.hasPrefix("mail_accounts|") }
        state.dirtyKeys = state.dirtyKeys.filter { !$0.hasPrefix("mail_accounts|") }
        projectionFailures = []
        var result = AppAccountDataSyncResult()
        var applied: [String] = []
        var captured = true
        var failed: Set<String> = []
        var uploadError: (any Error)?
        do { try await pushSessionDeletions(cipher: cipher, userID: String(userID), server: server,
                                       state: &state, stateKey: stateKey, result: &result)
        } catch { try Task.checkCancellation(); uploadError = error }

        // Discover IDs using revision indexes. Never decode an entire history here.
        let sessionScan = try sessions.store.sessionSyncSnapshot(storeID: state.sessionQueue.storeID, after: state.sessionQueue.revision)
        state.sessionQueue.enqueue(storeID: sessionScan.storeID, revision: sessionScan.revision, changed: sessionScan.changedIDs)
        let selectedSessions = state.sessionQueue.selected(limit: 64)
        let generation = defaults.integer(forKey: AppAccountSyncSignal.projectionGenerationKey)
        let emptyMail = MailSyncSnapshot(storeID: "", revision: 0, messageIDs: [])
        try saveState(state, key: stateKey)

        // Read the latest version of just these records before publishing local edits.
        // This preserves merges without waiting for the historical snapshot cursor.
        var live = try await projections(memorySnapshot: nil, mailSnapshot: emptyMail, baseAccount: account,
                                         sessionIDs: selectedSessions)
        var supportsCurrentRecords = true
        let repairs = retryBatch(state.recordRepairs.filter { !$0.hasPrefix("skills|") }, after: state.recordRepairAfter)
        state.recordRepairAfter = repairs.last
        let keys = Set(live.keys).union(repairs).sorted().map { key -> ConnorSyncRecordKey in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            return ConnorSyncRecordKey(collection: parts[0], recordId: parts[1])
        }
        do {
            try await mergeCurrentRecords(keys, local: live, cipher: cipher, account: account, userID: userID,
                server: server, deviceID: deviceID, state: &state, syncResult: &result,
                appliedKeys: &applied, capturedLocalChanges: &captured)
        } catch ConnorBackendAPIError.server(status: 404, message: _) {
            supportsCurrentRecords = false
        }
        try saveState(state, key: stateKey)
        if supportsCurrentRecords {
            live = try await projections(memorySnapshot: nil, mailSnapshot: emptyMail, baseAccount: account, sessionIDs: selectedSessions)
            do {
            failed.formUnion(try await upload(live, liveMemoryKeys: [], appliedKeys: applied, cipher: cipher,
                accountScope: account, userID: userID, serverScope: server, state: &state, stateKey: stateKey, syncResult: &result))
            } catch { try Task.checkCancellation(); uploadError = error }
            state.sessionQueue.finish(Set(selectedSessions.filter { id in
                let key = recordKey("sessions", id)
                return uploadError == nil && state.pending[key] == nil && !failed.contains(key)
            }))
            try saveState(state, key: stateKey)
            if !applied.isEmpty { await onReceived?(result) }
        }

        // One history page per pass; durable cursors permit cancellation and restart.
        if state.repairVersion < 5 {
            let page = try await identity.syncSnapshot(afterID: state.snapshotAfterID)
            if state.snapshotCursor == nil { state.snapshotCursor = page.cursor }
            try await consume(page.changes, snapshot: true, cipher: cipher, account: account, userID: String(userID), server: server,
                deviceID: deviceID, state: &state, syncResult: &result, appliedKeys: &applied, capturedLocalChanges: &captured)
            guard !page.hasMore || page.nextRecordId > state.snapshotAfterID else { throw ConnorBackendAPIError.invalidResponse }
            result.hasReceiveProgress = result.hasReceiveProgress || page.nextRecordId > state.snapshotAfterID
            state.snapshotAfterID = page.nextRecordId
            // New changes can be read immediately while snapshot repair keeps its own position.
            if supportsCurrentRecords { state.cursor = max(state.cursor, state.snapshotCursor ?? 0) }
            if !page.hasMore {
                state.cursor = max(state.cursor, state.snapshotCursor ?? 0)
                state.repairVersion = 5; state.snapshotAfterID = 0; state.snapshotCursor = nil
            }
            result.hasMoreHistory = page.hasMore
            try saveState(state, key: stateKey)
        }
        let page = try await identity.pullSyncChanges(cursor: state.cursor)
        try await consume(page.changes, cipher: cipher, account: account, userID: String(userID), server: server,
            deviceID: deviceID, state: &state, syncResult: &result, appliedKeys: &applied, capturedLocalChanges: &captured)
        guard page.nextCursor >= state.cursor, !page.hasMore || page.nextCursor > state.cursor else { throw ConnorBackendAPIError.invalidResponse }
        result.hasReceiveProgress = result.hasReceiveProgress || page.nextCursor > state.cursor
        state.cursor = page.nextCursor
        result.hasMoreHistory = result.hasMoreHistory || page.hasMore
        let pendingKeys = retryBatch(Set(state.pending.keys.filter { !$0.hasPrefix("skills|") }), after: state.pendingRetryAfter)
        state.pendingRetryAfter = pendingKeys.last
        try saveState(state, key: stateKey) // Receive cursor and encrypted failures survive a dependency-fetch failure.
        do {
        try await consumeWithDependencies(pendingKeys.compactMap { state.pending[$0] }, cipher: cipher, account: account, userID: String(userID), server: server,
            deviceID: deviceID, state: &state, syncResult: &result, appliedKeys: &applied, capturedLocalChanges: &captured)
        } catch { try Task.checkCancellation(); uploadError = error }
        try saveState(state, key: stateKey)
        if !applied.isEmpty { await onReceived?(result) }

        // Older servers remain safe: do not publish potentially divergent local
        // sessions before their historical baseline has been merged.
        if !supportsCurrentRecords {
            if result.hasMoreHistory { return result }
            live = try await projections(memorySnapshot: nil, mailSnapshot: emptyMail, baseAccount: account, sessionIDs: selectedSessions)
            failed.formUnion(try await upload(live, liveMemoryKeys: [], appliedKeys: applied, cipher: cipher,
                accountScope: account, userID: userID, serverScope: server, state: &state, stateKey: stateKey, syncResult: &result))
            state.sessionQueue.finish(Set(selectedSessions.filter { !failed.contains(recordKey("sessions", $0)) }))
        }

        let memoryScan = try memory?.accountSyncSnapshot(storeID: state.memoryQueue.storeID ?? state.memoryStoreID,
                                                        after: state.memoryQueue.revision ?? state.memoryRevision)
        if let scan = memoryScan {
            let collections = scan.changedIDs.keys.sorted()
            let count = scan.changedIDs.values.map(\.count).max() ?? 0
            let changed = (0..<count).flatMap { index in collections.compactMap { collection -> String? in
                guard let ids = scan.changedIDs[collection], index < ids.count else { return nil }
                return recordKey(collection, ids[index])
            } }
            state.memoryQueue.enqueue(storeID: scan.storeID, revision: scan.revision, changed: changed)
        }
        let mailScan = try await prepareMailSnapshot(state: state)
        state.mailQueue.enqueue(storeID: mailScan.storeID, revision: mailScan.revision, changed: Array(mailScan.messageIDs.reversed()))
        let memoryIDs = state.memoryQueue.selected(limit: 128)
        let mailIDs = state.mailQueue.selected(limit: 32)
        try saveState(state, key: stateKey) // IDs and watermark are durable before decoding or uploading.
        if supportsCurrentRecords {
            let historyKeys = memoryIDs.map { key -> ConnorSyncRecordKey in
                let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                return ConnorSyncRecordKey(collection: parts[0], recordId: parts[1])
            } + mailIDs.map { ConnorSyncRecordKey(collection: "mail_messages", recordId: $0) }
            try await mergeCurrentRecords(historyKeys, local: [:], cipher: cipher, account: account, userID: userID,
                server: server, deviceID: deviceID, state: &state, syncResult: &result,
                appliedKeys: &applied, capturedLocalChanges: &captured)
        }
        var historical: [String: ConnorJSONValue] = [:]
        let deletedMemoryKeys = Set(memoryIDs.filter { memoryScan?.liveKeys.contains($0) == false })
        let memoryGroups = Dictionary(grouping: memoryIDs.filter { !deletedMemoryKeys.contains($0) }) {
            String($0.split(separator: "|", maxSplits: 1)[0])
        }
        for collection in memoryGroups.keys.sorted() {
            let keys = memoryGroups[collection] ?? []
            let ids = keys.map { String($0.split(separator: "|", maxSplits: 1)[1]) }
            do {
                let snapshot = memoryScan?.selecting([collection: ids])
                historical.merge(try await projections(memorySnapshot: snapshot, mailSnapshot: emptyMail, baseAccount: account,
                                                      sessionIDs: [], includeControls: false)) { _, new in new }
            } catch {
                try Task.checkCancellation()
                // A corrupt row must not hold up the rest of its collection.
                // Only the exceptional path falls back to individual reads.
                for key in keys {
                    let id = String(key.split(separator: "|", maxSplits: 1)[1])
                    do {
                        let snapshot = memoryScan?.selecting([collection: [id]])
                        historical.merge(try await projections(memorySnapshot: snapshot, mailSnapshot: emptyMail, baseAccount: account,
                                                              sessionIDs: [], includeControls: false)) { _, new in new }
                    } catch {
                        try Task.checkCancellation(); failed.insert(key)
                        AppPerformanceLog.chatTurnLogger.warning("account.sync.history-deferred collection=\(collection, privacy: .public)")
                    }
                }
            }
        }
        for id in mailIDs {
            do {
                let snapshot = MailSyncSnapshot(storeID: mailScan.storeID, revision: mailScan.revision, messageIDs: [id])
                historical.merge(try await projections(memorySnapshot: nil, mailSnapshot: snapshot, baseAccount: account,
                                                      sessionIDs: [], includeControls: false)) { _, new in new }
            } catch { try Task.checkCancellation(); failed.insert(recordKey("mail_messages", id)) }
        }
        do {
        failed.formUnion(try await upload(historical, liveMemoryKeys: memoryScan?.liveKeys ?? [], appliedKeys: applied, cipher: cipher,
            accountScope: account, userID: userID, serverScope: server, state: &state, stateKey: stateKey, syncResult: &result,
            includeDeletions: false, deleteKeys: deletedMemoryKeys))
        } catch { try Task.checkCancellation(); uploadError = error }
        if uploadError == nil {
        state.memoryQueue.finish(Set(memoryIDs.filter { !failed.contains($0) && state.pending[$0] == nil }))
        state.mailQueue.finish(Set(mailIDs.filter { !failed.contains(recordKey("mail_messages", $0)) && state.pending[recordKey("mail_messages", $0)] == nil }))
        }
        if state.memoryQueue.ids.isEmpty, let memoryScan { state.memoryStoreID = memoryScan.storeID; state.memoryRevision = memoryScan.revision }
        if state.mailQueue.ids.isEmpty { state.mailStoreID = mailScan.storeID; state.mailRevision = mailScan.revision }
        try saveState(state, key: stateKey)
        defaults.set(generation, forKey: "ConnorAccountSyncScannedProjectionGeneration.\(account)")
        result.hasMoreHistory = result.hasMoreHistory || !state.sessionQueue.ids.isEmpty || !state.memoryQueue.ids.isEmpty || !state.mailQueue.ids.isEmpty
        // Leave obsolete queue payloads on disk, outside the active retry and failure counts.
        let activePending = state.pending.keys.filter { !$0.hasPrefix("skills|") }
        let activeFailures = failed.union(state.recordRepairs).filter { !$0.hasPrefix("skills|") }
        if !activePending.isEmpty || !activeFailures.isEmpty {
            result.failureMessage = "部分数据尚未同步：\(activePending.count) 条接收待修复，\(activeFailures.count) 条上传未确认，将自动重试。其他变化继续同步。"
        } else if !result.hasMoreHistory && state.dirtyKeys.contains(where: { !$0.hasPrefix("skills|") }) {
            result.failureMessage = "仍有未确认的同步记录，已保留并将自动重试。"
        } else if !supportsCurrentRecords {
            result.failureMessage = "当前服务器需要更新，才能在历史补同步期间即时同步新变化。"
        }
        if let uploadError { throw uploadError }
        let reminderUser = await identity.currentUser?.id
        let reminderServer = await identity.accountSyncOrigin
        let reminderEnabled = await identity.isDeviceSyncEnabled
        let reminderGeneration = await identity.authenticationGeneration
        if !result.hasMoreHistory, result.failureMessage == nil, reminderEnabled, reminderUser == userID, reminderServer == server, reminderGeneration == reminderAuthGeneration, let reminderRuntime, let reminderContext {
            // Reminder scheduling cannot turn a durable successful account sync into a failure.
            try? reminderRuntime.confirmReminderSync(account: account,device: deviceID,expectedContext: reminderContext)
        }
        return result
    }

    private func prepareMailSnapshot(state: PersistedState) async throws -> MailSyncSnapshot {
        let sharedMail = SharedMailStore(configDirectory: settings.configDirectory)
        if let localMail = mail as? any MailStoreProtocol { try await sharedMail.capture(from: localMail) }
        return try sharedMail.syncSnapshot(storeID: state.mailQueue.storeID ?? state.mailStoreID, after: state.mailQueue.revision ?? state.mailRevision)
    }

    private func projections(memorySnapshot: SQLiteMemoryOSStore.AccountSyncSnapshot?, mailSnapshot: MailSyncSnapshot, baseAccount: String, sessionIDs: [String], includeControls: Bool = true) async throws -> [String: ConnorJSONValue] {
        var values: [String: ConnorJSONValue] = [:]
        if includeControls {
        for record in try ledgerStore(account: baseAccount).syncRecords() where !record.deleted {
            values[recordKey(record.collection, record.id)] = .object(record.value)
        }
        let apps = try BaseLibraryStore(directory:miniAppDirectory);defer{apps.close()}
        for (appID,snapshot) in try apps.accountSnapshots(account:baseAccount) {
            for (id,data) in try BaseAccountTransport.project(appID:appID,snapshot:JSONSerialization.data(withJSONObject:snapshot,options:[.sortedKeys,.withoutEscapingSlashes])) {
                values[recordKey("base_apps",id)] = try decoder.decode(ConnorJSONValue.self,from:data)
            }
        }

        }
        for id in sessionIDs {
            do {
            guard let session = try sessions.loadSession(id: id), session.governance.deletedAt == nil else { continue }
            for (id, payload) in try SessionChunks.project(id: session.id, payload: jsonValue(ConnorPortableSession(session))) {
                values[recordKey("sessions", id)] = payload
            }
            } catch { try Task.checkCancellation(); projectionFailures.insert(recordKey("sessions", id)) }
        }
        if includeControls {
        let runtimeSettings = try settings.loadOrCreateDefault()
        values[recordKey("settings", "personality")] = try jsonValue(SyncPersonality(runtimeSettings))
        values[recordKey("settings", "user_preferences")] = try jsonValue(
            SyncUserPreferences(
                runtimeSettings.preferences,
                updatedAtMillis: runtimeSettings.userPreferencesUpdatedAt
            )
        )
        }
        if let memory, let memorySnapshot {
            // Decode changed records in bounded batches. Unchanged rows are
            // represented by liveKeys for deletion checks, not full JSON payloads.
            func batches(_ collection: String) -> [[String]] {
                let ids = memorySnapshot.changedIDs[collection] ?? []
                return stride(from: 0, to: ids.count, by: 128).map {
                    Array(ids[$0..<min($0 + 128, ids.count)])
                }
            }
            for ids in batches("memory_l0") {
                try Task.checkCancellation()
                for provenance in try memory.listAllProvenanceObjects(ids: ids) {
                    values[recordKey(SyncCollection.memoryL0, provenance.id)] = try jsonValue(SyncL0Provenance(provenance: provenance))
                }
            }
            for ids in batches("memory_l0_spans") {
                try Task.checkCancellation()
                for span in try memory.listAllProvenanceSpans(ids: ids) {
                    values[recordKey(SyncCollection.memoryL0Spans, span.id)] = try jsonValue(SyncL0Span(span: span))
                }
            }
            for ids in batches("memory_l1") {
                try Task.checkCancellation()
                for event in try memory.listAllCaptureEvents(ids: ids).filter({ $0.processingState == .pending }) {
                    values[recordKey(SyncCollection.memoryL1, event.id)] = try jsonValue(SyncL1Capture(event: event))
                }
            }
            for ids in batches("memory_l2") {
                try Task.checkCancellation()
                for statement in try memory.listAllStatements(ids: ids) {
                    values[recordKey(SyncCollection.memoryL2, statement.id)] = try jsonValue(SyncMemoryL2Statement(statement))
                }
            }
            for ids in batches("memory_l2_nodes") {
                try Task.checkCancellation()
                for node in try memory.listAllNodes(ids: ids) {
                    values[recordKey(SyncCollection.memoryL2Nodes, node.id)] = try jsonValue(SyncMemoryL2Node(node))
                }
            }
            for ids in batches("memory_l3") {
                try Task.checkCancellation()
                for belief in try memory.listAllBeliefs(ids: ids) {
                    values[recordKey(SyncCollection.memoryL3, belief.id)] = try jsonValue(SyncMemoryL3Belief(belief))
                }
            }
            for ids in batches("memory_l4_entities") {
                try Task.checkCancellation()
                for entity in try memory.listAllEntities(ids: ids) {
                    values[recordKey(SyncCollection.memoryL4Entities, entity.id)] = try jsonValue(SyncMemoryL4Entity(entity))
                }
            }
            for ids in batches("memory_l4_relations") {
                try Task.checkCancellation()
                for relation in try memory.listAllEntityStatements(ids: ids) {
                    values[recordKey(SyncCollection.memoryL4Relations, relation.id)] = try jsonValue(SyncMemoryL4Relation(relation))
                }
            }
        }
        // 会话标签定义（名称/颜色/图标）随账号同步：以最近编辑时间合并，删除同样传播。
        if includeControls, let governance {
            let config = try governance.loadOrCreateDefault()
            for label in config.labels {
                values[recordKey(SyncCollection.governanceLabels, label.id)] = try jsonValue(label)
            }
        }
        // RSS 订阅源：只同步跨端共享字段（id/feedURL/displayName/createdAt/updatedAt），
        // 分组/阅读状态/健康度等本机状态不参与账号同步。
        if includeControls, let rss {
            for source in try await rss.listSources() {
                values[recordKey(SyncCollection.rssSubscriptions, source.id.rawValue)] = try jsonValue(SyncRSSSubscription(source))
            }
        }
        let sharedMail = SharedMailStore(configDirectory: settings.configDirectory)
        for message in try sharedMail.changedMessages(mailSnapshot) {
            try Task.checkCancellation()
            for (id, payload) in try SessionChunks.project(id: message.id, payload: SharedMailStore.wire(message), mail: true) {
                values[recordKey("mail_messages", id)] = payload
            }
        }
        // AI 连接：连接定义与 API Key（明文随 E2EE 信封传输）随账号同步；Codex/Copilot
        // 订阅连接只共享定义、OAuth 凭据设备特定不同步。从未保存过连接（同步时间戳为 0）
        // 或列表为空时不投影，避免一台空设备把其它端已配置的连接清空。
        if includeControls, let llm, let wire = try llm.accountSyncProjection() {
            values[recordKey(SyncCollection.settings, "ai_connections")] = try jsonValue(wire)
        }
        return values
    }

    private func apply(_ change: ConnorSyncChange, allowSessionRestore: Bool = false) async throws -> AppliedChangeKind? {
        switch (change.collection, change.recordId) {
        // 合并同步：tombstone 集合（L0/L1 记忆层、标签、RSS 订阅源与会话）
        // 按“最新操作优先”应用删除；其它集合的远端变化一律合并落库。
        case ("notes", _):
            var canonical = change
            canonical.collection = "sessions"
            if change.deleted {
                let _: SyncTombstone = try decode(change.payload)
                try sessions.deleteSession(sessionID: canonical.recordId, isRemoteSync: false)
                return .session(canonical.recordId)
            }
            if !change.deleted {
                struct LegacyNote: Decodable { var id: String; var title: String; var content: String; var createdAt: Int64; var updatedAt: Int64; var sessionId: String? }
                let note: LegacyNote = try decode(change.payload)
                canonical.recordId = note.sessionId ?? note.id
                canonical.payload = .object([
                    "id": .string(canonical.recordId), "title": .string(note.title), "kind": .string("note"),
                    "archived": .bool(false), "labels": .array([]), "createdAt": .number(Double(note.createdAt)), "updatedAt": .number(Double(note.updatedAt)),
                    "messages": .array([.object(["id": .string((try sessions.loadSession(id: canonical.recordId))?.messages.first(where: { $0.role == .user })?.id ?? "note-body-" + note.id), "role": .string("user"), "content": .string(note.content), "createdAt": .number(Double(note.updatedAt)), "status": .string("complete")])])
                ])
            }
            return try await apply(canonical, allowSessionRestore: allowSessionRestore)
        case ("sessions", let id):
            if change.deleted {
                // 会话 tombstone 是终态：本机未同步编辑不得把其它端已删除的会话复活。
                let _: SyncTombstone = try decode(change.payload)
                let local = (try? sessions.loadSession(id: id)) ?? nil
                if local != nil {
                    try sessions.deleteSession(sessionID: id, isRemoteSync: true)
                }
                return .session(id)
            } else {
                let portable: ConnorPortableSession = try decode(change.payload)
                guard portable.id == id else { throw ConnorBackendAPIError.invalidResponse }
                if let local = try sessions.loadSession(id: id), local.governance.deletedAt != nil {
                    guard allowSessionRestore else { return nil }
                    try sessions.store.restoreSession(id: id, restoredAt: Date(timeIntervalSince1970: Double(portable.updatedAt) / 1_000))
                }
                _ = try sessions.saveSession(portable.merging(into: try sessions.loadSession(id: id)))
                return .session(id)
            }
        case ("settings", "personality"):
            let wire: SyncPersonality = try decode(change.payload)
            try settings.applySyncedPersonality(wire.connorPersonality(), revision: wire.revision ?? 0, updatedAtMillis: wire.updatedAt ?? 0)
            return .settings
        case ("settings", "user_preferences") where !change.deleted:
            // 用户偏好按“最后设置时间”生效：远端不晚于本机设置时间则忽略；
            // 应用时只覆盖两端共有字段，保留本机独有字段。
            let wire: SyncUserPreferences = try decode(change.payload)
            let local = try settings.loadOrCreateDefault()
            let remoteMillis = wire.updatedAt
            let localMillis = local.userPreferencesUpdatedAt
            if remoteMillis > localMillis {
                var synced = local
                synced.preferences = wire.applying(to: local.preferences)
                synced.userPreferencesUpdatedAt = remoteMillis
                try settings.saveSynced(synced)
            }
            return .settings
        case ("settings", "ai_connections") where !change.deleted:
            // AI 连接按整条记录“后写者胜”：远端 updatedAt 比本地同步时间戳新才应用；
            // 应用语义=按远端连接列表对齐本地（upsert/删除/默认连接，见
            // AppLLMSettingsRepository.applyAccountSyncRecord），成功后广播连接变更通知。
            guard let llm else { return nil }
            let wire: SyncAIConnections = try decode(change.payload)
            if try llm.applyAccountSyncRecord(wire) {
                return .settings
            }
            return nil
        case ("memory_l0", let id):
            guard let memory else { return nil }
            try memory.withForeignKeysDisabled {
                if change.deleted {
                    try memory.deleteProvenanceObject(id: id)
                } else {
                    let wire: SyncL0Provenance = try decode(change.payload)
                    try memory.upsert(provenance: wire.makeProvenance())
                }
            }
            return nil
        case ("memory_l0_spans", let id):
            guard let memory else { return nil }
            try memory.withForeignKeysDisabled {
                if change.deleted {
                    try memory.deleteSpan(id: id)
                } else {
                    let wire: SyncL0Span = try decode(change.payload)
                    try memory.upsert(span: wire.makeSpan())
                }
            }
            return nil
        case ("memory_l1", let id):
            guard let memory else { return nil }
            try memory.withForeignKeysDisabled {
                if change.deleted {
                    try memory.deleteCaptureEvent(id: id)
                } else if let wire: SyncL1Capture = try? decode(change.payload) {
                    try memory.upsert(captureEvent: wire.makeCaptureEvent())
                } else {
                    // 历史后端曾把 tombstone 的 deleted 恒置 false，载荷只剩 updatedAt，
                    // 无法按 SyncL1Capture 解码。L1 是可重建的临时工作记忆（L0 永久保留），
                    // 这里按删除意图处理，避免同步卡死在“必填字段缺失”。
                    try memory.deleteCaptureEvent(id: id)
                }
            }
            return nil
        case ("memory_l2", _):
            guard let memory else { return nil }
            if change.deleted { try memory.withForeignKeysDisabled { try memory.deleteStatement(id: change.recordId) }; return nil }
            let wire: SyncMemoryL2Statement = try decode(change.payload)
            try memory.withForeignKeysDisabled { try memory.upsert(statement: wire.makeStatement()) }
            return nil
        case ("memory_l2_nodes", _):
            guard let memory else { return nil }
            if change.deleted { try memory.withForeignKeysDisabled { try memory.deleteNode(id: change.recordId) }; return nil }
            let wire: SyncMemoryL2Node = try decode(change.payload)
            try memory.withForeignKeysDisabled { try memory.upsert(node: wire.makeNode()) }
            return nil
        case ("memory_l3", _):
            guard let memory else { return nil }
            if change.deleted { try memory.withForeignKeysDisabled { try memory.deleteBelief(id: change.recordId) }; return nil }
            let wire: SyncMemoryL3Belief = try decode(change.payload)
            try memory.withForeignKeysDisabled { try memory.upsert(belief: wire.makeBelief()) }
            return nil
        case ("memory_l4_entities", _):
            guard let memory else { return nil }
            if change.deleted { try memory.withForeignKeysDisabled { try memory.deleteEntity(id: change.recordId) }; return nil }
            let wire: SyncMemoryL4Entity = try decode(change.payload)
            try memory.withForeignKeysDisabled { try memory.upsert(entity: wire.makeEntity()) }
            return nil
        case ("memory_l4_relations", _):
            guard let memory else { return nil }
            if change.deleted { try memory.withForeignKeysDisabled { try memory.deleteEntityStatement(id: change.recordId) }; return nil }
            let wire: SyncMemoryL4Relation = try decode(change.payload)
            try memory.withForeignKeysDisabled { try memory.upsert(entityStatement: wire.makeEntityStatement()) }
            return nil
        case ("governance_labels", let id):
            if !change.deleted, try AccountSyncLocalDeletions(directory: settings.configDirectory).pending()["governance_labels|\(id)"] != nil { return nil }
            guard let governance else { return nil }
            var config = try governance.loadOrCreateDefault()
            if change.deleted {
                // 删除按“最新操作优先”：远端删除时间比本地编辑时间新才删除。
                let tombstone: SyncTombstone = try decode(change.payload)
                let local = config.labels.first { $0.id == id }
                if tombstone.updatedAt > (local?.updatedAt ?? 0) {
                    config.labels.removeAll { $0.id == id }
                    try governance.saveSynced(config)
                    return .governanceLabels
                }
            } else {
                let wire: AgentSessionLabelDefinition = try decode(change.payload)
                let local = config.labels.first { $0.id == id }
                if local == nil || wire.updatedAt > local!.updatedAt {
                    if let index = config.labels.firstIndex(where: { $0.id == id }) {
                        config.labels[index] = wire
                    } else {
                        config.labels.append(wire)
                    }
                    try governance.saveSynced(config)
                    return .governanceLabels
                }
            }
            return nil
        case ("rss_subscriptions", let id):
            guard let rss else { return nil }
            let sourceID = RSSSourceID(rawValue: id)
            if change.deleted {
                // 删除按“最新操作优先”：远端删除时间比本地编辑时间新才删除。
                let tombstone: SyncTombstone = try decode(change.payload)
                let local = try await rss.source(id: sourceID)
                if tombstone.updatedAt > Int64((local?.updatedAt ?? .distantPast).timeIntervalSince1970 * 1_000) {
                    try await rss.applyRemoteDelete(id: sourceID)
                    try? await rss.clearPendingDelete(id: sourceID)
                    return .rssSubscriptions
                }
            } else {
                let wire: SyncRSSSubscription = try decode(change.payload)
                // URL 去重：同 URL 已存在不同 id（历史版本）时按“后更新者胜”，
                // 采用胜者 id，避免跨端出现重复订阅。
                let sources = try await rss.listSources()
                if let byURL = sources.first(where: { $0.feedURL.absoluteString == wire.feedURL && $0.id.rawValue != id }) {
                    if wire.updatedAt > Int64(byURL.updatedAt.timeIntervalSince1970 * 1_000) {
                        // 去重替换是远端驱动的合并，不是用户删除：不产生删除标记。
                        try await rss.applyRemoteDelete(id: byURL.id)
                        try await rss.saveSource(SyncRSSSubscription.makeSource(wire, local: nil))
                    }
                    return .rssSubscriptions
                }
                let local = try await rss.source(id: sourceID)
                if wire.updatedAt > Int64((local?.updatedAt ?? .distantPast).timeIntervalSince1970 * 1_000) {
                    try await rss.saveSource(SyncRSSSubscription.makeSource(wire, local: local))
                    return .rssSubscriptions
                }
            }
            return nil
        case ("mail_messages", let id):
            let value = try SharedMailStore.decode(change.payload)
            guard value.id == id else { throw ConnorBackendAPIError.invalidResponse }
            return try SharedMailStore(configDirectory: settings.configDirectory).apply(change.payload) ? .mailMessages : nil
        default: return nil
        }
    }

    private func record(_ kind: AppliedChangeKind, in result: inout AppAccountDataSyncResult) {
        switch kind {
        case .session(let id):
            result.appliedSessionChangeCount += 1
            result.appliedSessionIDs.insert(id)
        case .settings: result.appliedSettingsChangeCount += 1
        case .governanceLabels: result.appliedGovernanceLabelChangeCount += 1
        case .rssSubscriptions: result.appliedRSSChangeCount += 1
        case .mailMessages: result.appliedMailMessageChangeCount += 1
        }
    }

    private func jsonValue<T: Encodable>(_ value: T) throws -> ConnorJSONValue { try decoder.decode(ConnorJSONValue.self, from: encoder.encode(value)) }
    private func decode<T: Decodable>(_ payload: ConnorJSONValue) throws -> T { try decoder.decode(T.self, from: encoder.encode(payload)) }
    func payloadHash(_ payload: ConnorJSONValue) throws -> String {
        if let tag = SessionChunks.tag(payload) { return tag }
        if case .object(let root) = payload, root["mailboxAddress"] != nil, root["schemaVersion"] != nil { return try SharedMailStore.semanticHash(payload) }
        var canonical = payload
        // Most records are memory, or settings. Reject their shape before
        // encoding the entire payload merely to attempt a session decode.
        if case .object(let root) = payload,
           root["id"] != nil, root["title"] != nil,
           root["createdAt"] != nil, root["updatedAt"] != nil,
           root["archived"] != nil, root["labels"] != nil, root["messages"] != nil,
           var session = try? decode(payload) as ConnorPortableSession {
            // SQLite's ISO-8601 dates retain seconds, while other clients retain
            // milliseconds. Compare at local storage precision without re-uploading
            // a server-only session just because its dates or set order changed.
            func storedMillis(_ value: Int64) -> Int64 { Int64((Double(value) / 1_000).rounded(.down)) * 1_000 }
            session.createdAt = storedMillis(session.createdAt)
            session.updatedAt = storedMillis(session.updatedAt)
            session.labels = session.labels.sorted()
            session.messages = session.messages.map { message in
                var message = message
                message.createdAt = storedMillis(message.createdAt)
                message.status = "complete"
                return message
            }.sorted { $0.id < $1.id }
            canonical = try jsonValue(session)
        }
        let digest = SHA256.hash(data: try encoder.encode(canonical))
        let hex = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    private func canonicalMemoryHash(collection: String, payload: ConnorJSONValue) throws -> String {
        let normalized: ConnorJSONValue
        switch collection {
        case "memory_l0":
            let wire: SyncL0Provenance = try decode(payload)
            normalized = try jsonValue(SyncL0Provenance(provenance: wire.makeProvenance()))
        case "memory_l0_spans":
            let wire: SyncL0Span = try decode(payload)
            normalized = try jsonValue(SyncL0Span(span: wire.makeSpan()))
        case "memory_l1":
            guard let wire: SyncL1Capture = try? decode(payload) else { return try payloadHash(payload) }
            normalized = try jsonValue(SyncL1Capture(event: wire.makeCaptureEvent()))
        case "memory_l2":
            let wire: SyncMemoryL2Statement = try decode(payload)
            normalized = try jsonValue(SyncMemoryL2Statement(wire.makeStatement()))
        case "memory_l2_nodes":
            let wire: SyncMemoryL2Node = try decode(payload)
            normalized = try jsonValue(SyncMemoryL2Node(wire.makeNode()))
        case "memory_l3":
            let wire: SyncMemoryL3Belief = try decode(payload)
            var belief = wire.makeBelief()
            // The store intentionally retains an existing belief's creation time.
            // Only that immutable field is local; new edits still compare against
            // the remote statement/domain/updatedAt baseline.
            if let existing = try memory?.listAllBeliefs(ids: [wire.id]).first { belief.createdAt = existing.createdAt }
            normalized = try jsonValue(SyncMemoryL3Belief(belief))
        case "memory_l4_entities":
            let wire: SyncMemoryL4Entity = try decode(payload)
            normalized = try jsonValue(SyncMemoryL4Entity(wire.makeEntity()))
        case "memory_l4_relations":
            let wire: SyncMemoryL4Relation = try decode(payload)
            normalized = try jsonValue(SyncMemoryL4Relation(wire.makeEntityStatement()))
        default: normalized = payload
        }
        return try payloadHash(normalized)
    }

    private func decrypted(_ change: ConnorSyncChange, using cipher: AccountSyncPayloadCipher) throws -> (change: ConnorSyncChange, encrypted: Bool) {
        let clear = try cipher.decrypt(change.payload, collection: change.collection, recordID: change.recordId)
        var result = change
        try AccountLedgerNoticeSyncGuard.validateReceived(collection: change.collection,id: change.recordId,clear: clear.payload,header: change.ledgerNotice)
        result.payload = clear.payload
        return (result, clear.encrypted)
    }
    private func recordKey(_ collection: String, _ id: String) -> String { "\(collection)|\(id)" }
    private func loadState(key: String) throws -> PersistedState {
        guard let data = defaults.data(forKey: key) else { cachedCheckpoint = nil; return PersistedState() }
        if let cachedCheckpoint, cachedCheckpoint.key == key, cachedCheckpoint.data == data { return cachedCheckpoint.state }
        let state: PersistedState
        do { state = try decoder.decode(PersistedState.self, from: data) }
        catch {
            cachedCheckpoint = nil
            throw NSError(domain: "ConnorAccountSync", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法读取已有同步进度，已保留原数据并停止本轮同步，未重置或跳过任何记录。"])
        }
        cachedCheckpoint = (key, data, state)
        defaults.set(state.cursor, forKey: key.replacingOccurrences(of: "ConnorAccountSyncState.", with: "ConnorAccountSyncCursor."))
        return state
    }
    private func saveState(_ state: PersistedState, key: String) throws {
        // Compare the complete state before encoding, including pending changes,
        // fragments and repair progress. Empty polls need no JSON work or write.
        if let cachedCheckpoint, cachedCheckpoint.key == key, cachedCheckpoint.state == state { return }
        let data = try checkpointEncoder.encode(state)
        defaults.set(data, forKey: key)
        defaults.set(state.cursor, forKey: key.replacingOccurrences(of: "ConnorAccountSyncState.", with: "ConnorAccountSyncCursor."))
        cachedCheckpoint = (key, data, state)
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] { stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) } }
}
