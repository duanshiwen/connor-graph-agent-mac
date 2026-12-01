import Foundation
import SQLite3

public struct AgentSessionMetadataRecord: Sendable, Equatable {
    public var session: AgentSession
    public var messageCount: Int

    public init(session: AgentSession, messageCount: Int) {
        self.session = session
        self.messageCount = messageCount
    }
}

public struct AgentSessionMetadataSummary: Sendable, Equatable {
    public var totalCount: Int
    public var countsByStatusRawValue: [String: Int]
    public var countsByLabelID: [String: Int]

    public init(totalCount: Int, countsByStatusRawValue: [String: Int], countsByLabelID: [String: Int]) {
        self.totalCount = totalCount
        self.countsByStatusRawValue = countsByStatusRawValue
        self.countsByLabelID = countsByLabelID
    }
}

public struct AgentSessionMessagePage: Sendable, Equatable {
    public var messages: [AgentMessage]
    public var nextBeforePosition: Int?

    public init(messages: [AgentMessage], nextBeforePosition: Int?) {
        self.messages = messages
        self.nextBeforePosition = nextBeforePosition
    }
}
import ConnorGraphCore
import ConnorGraphCore
import ConnorGraphMemory

public enum PersistedSessionBackgroundTaskStatus: String, Codable, Equatable, Sendable {
    case queued
    case running
    case succeeded
    case failed
    case interrupted
}

public struct PersistedSessionBackgroundTask: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var sessionID: String
    public var kind: String
    public var title: String
    public var detail: String
    public var status: PersistedSessionBackgroundTaskStatus
    public var createdAt: Date
    public var updatedAt: Date
    public var errorMessage: String?
    public var payloadJSON: String

    public init(
        id: String,
        sessionID: String,
        kind: String,
        title: String,
        detail: String,
        status: PersistedSessionBackgroundTaskStatus,
        createdAt: Date,
        updatedAt: Date,
        errorMessage: String? = nil,
        payloadJSON: String = "{}"
    ) {
        self.id = id
        self.sessionID = sessionID
        self.kind = kind
        self.title = title
        self.detail = detail
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.errorMessage = errorMessage
        self.payloadJSON = payloadJSON
    }
}

public enum SQLiteGraphKernelStoreError: Error, Equatable, CustomStringConvertible {
    case openFailed(String)
    case executeFailed(String)
    case prepareFailed(String)
    case bindFailed(String)
    case stepFailed(String)
    case decodeFailed(String)
    case pendingApprovalNotFound(String)
    case invalidPendingApprovalResolution(String)

    public var description: String {
        switch self {
        case .openFailed(let message): "openFailed: \(message)"
        case .executeFailed(let message): "executeFailed: \(message)"
        case .prepareFailed(let message): "prepareFailed: \(message)"
        case .bindFailed(let message): "bindFailed: \(message)"
        case .stepFailed(let message): "stepFailed: \(message)"
        case .decodeFailed(let message): "decodeFailed: \(message)"
        case .pendingApprovalNotFound(let requestID): "pendingApprovalNotFound: \(requestID)"
        case .invalidPendingApprovalResolution(let message): "invalidPendingApprovalResolution: \(message)"
        }
    }
}

public struct GraphSchemaHealthReport: Sendable, Equatable {
    public enum Status: String, Sendable, Codable, Equatable {
        case healthy
        case warning
        case migrationRequired = "migration_required"
    }

    public var expectedVersion: Int
    public var actualVersion: Int
    public var status: Status
    public var missingTables: [String]
    public var missingIndexes: [String]
    public var checkedAt: Date

    public init(
        expectedVersion: Int,
        actualVersion: Int,
        status: Status,
        missingTables: [String] = [],
        missingIndexes: [String] = [],
        checkedAt: Date = Date()
    ) {
        self.expectedVersion = expectedVersion
        self.actualVersion = actualVersion
        self.status = status
        self.missingTables = missingTables
        self.missingIndexes = missingIndexes
        self.checkedAt = checkedAt
    }

    public var isHealthy: Bool { status == .healthy }

    public var summary: String {
        switch status {
        case .healthy:
            return "Graph schema v\(actualVersion) healthy"
        case .warning:
            let missing = (missingTables + missingIndexes).joined(separator: ", ")
            return "Graph schema v\(actualVersion) warning: missing \(missing)"
        case .migrationRequired:
            return "Graph schema v\(actualVersion) requires migration to v\(expectedVersion)"
        }
    }
}

public final class SQLiteGraphKernelStore: @unchecked Sendable {
    private var sessionSyncTrackingInstalled = false
    public static let currentSchemaVersion = 2

    private static let requiredSchemaTables: Set<String> = [
        "graph_episodes_v3",
        "graph_entities",
        "graph_statements",
        "graph_ontology_classes",
        "graph_anomalies",
        "graph_jobs_v3",
        "agent_sessions",
        "notes",
        "note_projection_tombstones",
        "note_projection_claims",
        "note_search_docs",
        "note_search_fts",
        "session_background_tasks",
        "agent_runs",
        "conversation_summary_states",
        "conversation_compaction_records",
        "agent_events",
        "agent_audit_events",
        "agent_pending_approvals",
        "session_pending_plans",
        "session_branch_records",
        "graph_entities_fts",
        "graph_statements_fts",
        "graph_episodes_fts"
    ]

    private static let requiredSchemaIndexes: Set<String> = [
        "idx_graph_entities_kind",
        "idx_graph_statements_subject",
        "idx_graph_statements_object",
        "idx_graph_statements_predicate",
        "idx_graph_anomalies_graph_status",
        "idx_graph_jobs_v3_runnable",
        "idx_agent_sessions_updated",
        "idx_conversation_compaction_records_session",
        "idx_agent_sessions_updated_page",
        "idx_agent_sessions_governance",
        "idx_notes_source_message",
        "idx_notes_projection_queue",
        "idx_session_background_tasks_session",
        "idx_session_background_tasks_status",
        "idx_agent_events_run",
        "idx_agent_audit_events_run",
        "idx_agent_pending_approvals_run",
        "idx_agent_pending_approvals_status",
        "idx_agent_pending_approvals_status_page",
        "idx_session_pending_plans_session",
        "idx_session_pending_plans_status",
        "idx_session_branch_records_source",
        "idx_session_branch_records_target"
    ]

    private var db: OpaquePointer?
    private let databaseLock = NSRecursiveLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let iso8601Formatter = ISO8601DateFormatter()
    private let iso8601FormatterLock = NSLock()

    public init(path: String) throws {
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
            throw SQLiteGraphKernelStoreError.openFailed(Self.message(db))
        }
        guard sqlite3_busy_timeout(db, 5_000) == SQLITE_OK else {
            throw SQLiteGraphKernelStoreError.openFailed(Self.message(db))
        }
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA journal_mode = WAL;")
    }

    deinit {
        databaseLock.lock()
        sqlite3_close(db)
        db = nil
        databaseLock.unlock()
    }

    public func migrate() throws {
        try execute("PRAGMA foreign_keys = ON;")
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_episodes_v3 (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            source_type TEXT NOT NULL,
            source_id TEXT,
            title TEXT NOT NULL,
            content TEXT NOT NULL,
            source_description TEXT NOT NULL,
            occurred_at TEXT NOT NULL,
            ingested_at TEXT NOT NULL,
            session_id TEXT,
            work_object_id TEXT,
            status TEXT NOT NULL,
            metadata_json TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_episodes_v3_graph_time ON graph_episodes_v3(graph_id, occurred_at DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_entities (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            name TEXT NOT NULL,
            stable_key TEXT NOT NULL,
            entity_kind TEXT NOT NULL,
            scope TEXT NOT NULL,
            canonical_class_id TEXT,
            aliases_json TEXT NOT NULL,
            summary TEXT NOT NULL,
            confidence REAL NOT NULL,
            status TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            valid_from TEXT,
            valid_until TEXT,
            superseded_by_entity_id TEXT,
            metadata_json TEXT NOT NULL,
            UNIQUE(graph_id, stable_key)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_entities_kind ON graph_entities(graph_id, entity_kind, status);")
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_entities_scope_kind ON graph_entities(graph_id, scope, entity_kind, status);")
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_statements (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            subject_entity_id TEXT NOT NULL,
            predicate TEXT NOT NULL,
            object_entity_id TEXT NOT NULL,
            statement_text TEXT NOT NULL,
            edge_kind TEXT NOT NULL,
            valid_at TEXT NOT NULL,
            invalid_at TEXT,
            committed_at TEXT NOT NULL,
            reference_time TEXT,
            confidence REAL NOT NULL,
            belief_status TEXT NOT NULL,
            justifications_json TEXT NOT NULL,
            source_episode_ids_json TEXT NOT NULL,
            invalidated_by_statement_id TEXT,
            supersedes_statement_ids_json TEXT NOT NULL,
            metadata_json TEXT NOT NULL,
            CHECK (invalid_at IS NULL OR valid_at <= invalid_at),
            FOREIGN KEY(subject_entity_id) REFERENCES graph_entities(id),
            FOREIGN KEY(object_entity_id) REFERENCES graph_entities(id)
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_statements_subject ON graph_statements(graph_id, subject_entity_id, belief_status);")
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_statements_object ON graph_statements(graph_id, object_entity_id, belief_status);")
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_statements_predicate ON graph_statements(graph_id, predicate, belief_status);")
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_ontology_classes (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            class_entity_id TEXT NOT NULL,
            class_id TEXT NOT NULL,
            display_name TEXT NOT NULL,
            layer INTEGER NOT NULL,
            domain TEXT NOT NULL,
            lifecycle_status TEXT NOT NULL,
            description TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            metadata_json TEXT NOT NULL,
            UNIQUE(graph_id, class_id),
            FOREIGN KEY(class_entity_id) REFERENCES graph_entities(id)
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_anomalies (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            anomaly_type TEXT NOT NULL,
            statement_id TEXT NOT NULL,
            related_statement_ids_json TEXT NOT NULL,
            severity TEXT NOT NULL,
            status TEXT NOT NULL,
            detected_at TEXT NOT NULL,
            resolved_at TEXT,
            resolution_json TEXT NOT NULL,
            metadata_json TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_anomalies_graph_status ON graph_anomalies(graph_id, status, detected_at DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS graph_jobs_v3 (
            id TEXT PRIMARY KEY,
            graph_id TEXT NOT NULL,
            type TEXT NOT NULL,
            status TEXT NOT NULL,
            priority INTEGER NOT NULL,
            payload_json TEXT NOT NULL,
            attempt_count INTEGER NOT NULL,
            max_attempts INTEGER NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            next_run_at TEXT NOT NULL,
            started_at TEXT,
            finished_at TEXT,
            error_code TEXT,
            error_message TEXT,
            metadata_json TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_graph_jobs_v3_runnable ON graph_jobs_v3(graph_id, status, next_run_at, priority DESC);")
        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS graph_entities_fts USING fts5(
            entity_id UNINDEXED,
            graph_id UNINDEXED,
            entity_kind UNINDEXED,
            name,
            aliases,
            summary,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        """)
        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS graph_statements_fts USING fts5(
            statement_id UNINDEXED,
            graph_id UNINDEXED,
            predicate UNINDEXED,
            edge_kind UNINDEXED,
            statement_text,
            subject_name,
            object_name,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        """)
        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS graph_episodes_fts USING fts5(
            episode_id UNINDEXED,
            graph_id UNINDEXED,
            source_type UNINDEXED,
            title,
            content,
            source_description,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        """)

        // App integration tables
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_sessions (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            messages_json TEXT NOT NULL,
            message_count INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'todo',
            kind TEXT NOT NULL DEFAULT 'chat',
            labels_json TEXT NOT NULL DEFAULT '[]',
            is_archived INTEGER NOT NULL DEFAULT 0,
            is_flagged INTEGER NOT NULL DEFAULT 0,
            archived_at TEXT,
            deleted_at TEXT,
            read_state_json TEXT NOT NULL DEFAULT '{}',
            content_format TEXT NOT NULL DEFAULT 'markdown'
        );
        """)
        let hasSessionMessageCount = try columnNames(table: "agent_sessions").contains("message_count")
        try addColumnIfMissing(table: "agent_sessions", column: "message_count", definition: "INTEGER NOT NULL DEFAULT 0")
        if !hasSessionMessageCount {
            try execute("UPDATE agent_sessions SET message_count = COALESCE(json_array_length(messages_json), 0)")
        }
        try addColumnIfMissing(table: "agent_sessions", column: "status", definition: "TEXT NOT NULL DEFAULT 'todo'")
        try addColumnIfMissing(table: "agent_sessions", column: "kind", definition: "TEXT NOT NULL DEFAULT 'chat'")
        try addColumnIfMissing(table: "agent_sessions", column: "labels_json", definition: "TEXT NOT NULL DEFAULT '[]'")
        try addColumnIfMissing(table: "agent_sessions", column: "is_archived", definition: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "agent_sessions", column: "is_flagged", definition: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "agent_sessions", column: "archived_at", definition: "TEXT")
        try addColumnIfMissing(table: "agent_sessions", column: "deleted_at", definition: "TEXT")
        try addColumnIfMissing(table: "agent_sessions", column: "read_state_json", definition: "TEXT NOT NULL DEFAULT '{}'")
        try addColumnIfMissing(table: "agent_sessions", column: "content_format", definition: "TEXT NOT NULL DEFAULT 'markdown'")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_sessions_updated ON agent_sessions(updated_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_sessions_updated_page ON agent_sessions(updated_at DESC, id ASC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_sessions_governance ON agent_sessions(deleted_at, is_archived, status, updated_at DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_session_messages (
            session_id TEXT NOT NULL,
            position INTEGER NOT NULL,
            message_id TEXT NOT NULL,
            message_json TEXT NOT NULL,
            PRIMARY KEY (session_id, position)
        );
        """)
        try execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_agent_session_messages_id ON agent_session_messages(session_id, message_id);")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_session_messages_page ON agent_session_messages(session_id, position DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS conversation_summary_states (
            session_id TEXT PRIMARY KEY,
            revision INTEGER NOT NULL,
            state_json TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS conversation_compaction_records (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            generation INTEGER NOT NULL,
            record_json TEXT NOT NULL,
            created_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_conversation_compaction_records_session ON conversation_compaction_records(session_id, generation DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS notes (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL UNIQUE,
            source_message_id TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            content_format TEXT NOT NULL DEFAULT 'markdown',
            content_hash TEXT NOT NULL,
            source_updated_at TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            index_version INTEGER NOT NULL DEFAULT 0,
            projection_status TEXT NOT NULL DEFAULT 'pending',
            indexed_at TEXT,
            failure_count INTEGER NOT NULL DEFAULT 0,
            next_retry_at TEXT,
            last_error_code TEXT,
            origin_kind TEXT NOT NULL DEFAULT 'native',
            import_item_id TEXT,
            import_source_id TEXT,
            source_kind TEXT,
            source_identity TEXT,
            external_id TEXT,
            relative_path TEXT,
            source_created_at TEXT,
            lease_owner TEXT,
            lease_expires_at TEXT,
            import_hierarchy TEXT,
            import_parent_identity TEXT
        );
        """)
        try addColumnIfMissing(table: "notes", column: "import_hierarchy", definition: "TEXT")
        try addColumnIfMissing(table: "notes", column: "import_parent_identity", definition: "TEXT")
        try addColumnIfMissing(table: "notes", column: "content_format", definition: "TEXT NOT NULL DEFAULT 'markdown'")
        try execute("CREATE INDEX IF NOT EXISTS idx_notes_source_message ON notes(source_message_id);")
        try execute("CREATE INDEX IF NOT EXISTS idx_notes_projection_queue ON notes(projection_status, next_retry_at, lease_expires_at, updated_at);")
        try execute("CREATE INDEX IF NOT EXISTS idx_notes_index_version ON notes(index_version, indexed_at);")
        try execute("CREATE INDEX IF NOT EXISTS idx_notes_import_item ON notes(import_item_id) WHERE import_item_id IS NOT NULL;")
        try execute("""
        CREATE TABLE IF NOT EXISTS note_projection_tombstones (
            note_id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL UNIQUE,
            deleted_at TEXT NOT NULL
        );
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS note_projection_claims (
            session_id TEXT PRIMARY KEY,
            lease_owner TEXT NOT NULL,
            lease_expires_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_note_projection_claims_expiry ON note_projection_claims(lease_expires_at);")
        try execute("""
        CREATE TABLE IF NOT EXISTS note_search_docs (
            note_id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            origin_kind TEXT NOT NULL,
            source_kind TEXT,
            projection_status TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            index_version INTEGER NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_note_search_docs_updated ON note_search_docs(updated_at DESC, note_id ASC);")
        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS note_search_fts USING fts5(
            note_id UNINDEXED,
            title,
            body,
            indexed_text,
            tokenize = 'unicode61 remove_diacritics 2'
        );
        """)
        try execute("""
        INSERT OR IGNORE INTO agent_session_messages (session_id, position, message_id, message_json)
        SELECT session.id, CAST(message.key AS INTEGER), json_extract(message.value, '$.id'), message.value
        FROM agent_sessions AS session, json_each(session.messages_json) AS message
        WHERE json_extract(message.value, '$.id') IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM agent_session_messages AS existing
              WHERE existing.session_id = session.id
          )
        """)
        try execute("""
        CREATE TABLE IF NOT EXISTS session_background_tasks (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            detail TEXT NOT NULL,
            status TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            error_message TEXT,
            payload_json TEXT NOT NULL DEFAULT '{}'
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_session_background_tasks_session ON session_background_tasks(session_id, created_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_session_background_tasks_status ON session_background_tasks(session_id, status, updated_at DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_runs (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            group_id TEXT NOT NULL,
            status TEXT NOT NULL,
            started_at TEXT NOT NULL,
            completed_at TEXT,
            model TEXT,
            metadata_json TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_runs_session ON agent_runs(session_id);")
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_events (
            id TEXT PRIMARY KEY,
            run_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            kind TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            sequence INTEGER,
            created_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_events_run ON agent_events(run_id, sequence);")
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_audit_events (
            id TEXT PRIMARY KEY,
            run_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            event_type TEXT NOT NULL,
            actor TEXT NOT NULL,
            capability TEXT,
            tool_name TEXT,
            decision TEXT,
            payload_json TEXT NOT NULL,
            created_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_audit_events_run ON agent_audit_events(run_id);")
        try execute("""
        CREATE TABLE IF NOT EXISTS agent_pending_approvals (
            id TEXT PRIMARY KEY,
            request_id TEXT NOT NULL UNIQUE,
            run_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            capability TEXT NOT NULL,
            tool_name TEXT,
            payload_json TEXT NOT NULL,
            status TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_pending_approvals_run ON agent_pending_approvals(run_id, created_at);")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_pending_approvals_status ON agent_pending_approvals(status, created_at);")
        try execute("CREATE INDEX IF NOT EXISTS idx_agent_pending_approvals_status_page ON agent_pending_approvals(status, created_at, id);")
        try execute("""
        CREATE TABLE IF NOT EXISTS session_pending_plans (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            title TEXT NOT NULL,
            markdown_path TEXT,
            content_reference TEXT,
            status TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            resolved_at TEXT,
            resolution_reason TEXT
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_session_pending_plans_session ON session_pending_plans(session_id, updated_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_session_pending_plans_status ON session_pending_plans(status, updated_at DESC);")
        try execute("""
        CREATE TABLE IF NOT EXISTS session_branch_records (
            id TEXT PRIMARY KEY,
            source_session_id TEXT NOT NULL,
            target_session_id TEXT NOT NULL,
            branch_point_message_id TEXT,
            branch_point_event_id TEXT,
            reason TEXT NOT NULL,
            created_at TEXT NOT NULL
        );
        """)
        try execute("CREATE INDEX IF NOT EXISTS idx_session_branch_records_source ON session_branch_records(source_session_id, created_at DESC);")
        try execute("CREATE INDEX IF NOT EXISTS idx_session_branch_records_target ON session_branch_records(target_session_id, created_at DESC);")
        try deleteCompletedToolCallEvents()
        try execute("PRAGMA user_version = \(Self.currentSchemaVersion);")
    }

    public func schemaHealthReport(now: Date = Date()) throws -> GraphSchemaHealthReport {
        let actualVersion = try schemaUserVersion()
        let tables = try tableNames()
        let indexes = try indexNames()
        let missingTables = Self.requiredSchemaTables.subtracting(tables).sorted()
        let missingIndexes = Self.requiredSchemaIndexes.subtracting(indexes).sorted()
        let status: GraphSchemaHealthReport.Status
        if actualVersion < Self.currentSchemaVersion {
            status = .migrationRequired
        } else if missingTables.isEmpty && missingIndexes.isEmpty {
            status = .healthy
        } else {
            status = .warning
        }
        return GraphSchemaHealthReport(
            expectedVersion: Self.currentSchemaVersion,
            actualVersion: actualVersion,
            status: status,
            missingTables: missingTables,
            missingIndexes: missingIndexes,
            checkedAt: now
        )
    }

    public func schemaUserVersion() throws -> Int {
        Int(try queryStrings(sql: "PRAGMA user_version;").first ?? "0") ?? 0
    }

    public func tableNames() throws -> Set<String> {
        Set(try queryStrings(sql: "SELECT name FROM sqlite_master WHERE type = 'table';"))
    }

    public func indexNames() throws -> Set<String> {
        Set(try queryStrings(sql: "SELECT name FROM sqlite_master WHERE type = 'index';"))
    }

    public func upsert(episode: GraphEpisodeV3) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_episodes_v3
        (id, graph_id, source_type, source_id, title, content, source_description, occurred_at, ingested_at, session_id, work_object_id, status, metadata_json)
        VALUES (\(quote(episode.id)), \(quote(episode.graphID)), \(quote(episode.sourceType.rawValue)), \(quote(episode.sourceID)), \(quote(episode.title)), \(quote(episode.content)), \(quote(episode.sourceDescription)), \(quote(iso(episode.occurredAt))), \(quote(iso(episode.ingestedAt))), \(quote(episode.sessionID)), \(quote(episode.workObjectID)), \(quote(episode.status.rawValue)), \(quote(json(episode.metadata))))
        """)
        try upsertEpisodeFTS(episode)
    }

    public func episode(id: String) throws -> GraphEpisodeV3? {
        let rows = try query(sql: "SELECT id, graph_id, source_type, source_id, title, content, source_description, occurred_at, ingested_at, session_id, work_object_id, status, metadata_json FROM graph_episodes_v3 WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeEpisode(row)
    }

    public func episodes(graphID: String, limit: Int = 200) throws -> [GraphEpisodeV3] {
        try query(sql: "SELECT id, graph_id, source_type, source_id, title, content, source_description, occurred_at, ingested_at, session_id, work_object_id, status, metadata_json FROM graph_episodes_v3 WHERE graph_id = \(quote(graphID)) ORDER BY occurred_at DESC LIMIT \(limit)").map(decodeEpisode)
    }

    public func upsert(entity: GraphEntity) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_entities
        (id, graph_id, name, stable_key, entity_kind, scope, canonical_class_id, aliases_json, summary, confidence, status, created_at, updated_at, valid_from, valid_until, superseded_by_entity_id, metadata_json)
        VALUES (\(quote(entity.id)), \(quote(entity.graphID)), \(quote(entity.name)), \(quote(entity.stableKey)), \(quote(entity.entityKind.rawValue)), \(quote(entity.scope.rawValue)), \(quote(entity.canonicalClassID)), \(quote(json(entity.aliases))), \(quote(entity.summary)), \(entity.confidence), \(quote(entity.status.rawValue)), \(quote(iso(entity.createdAt))), \(quote(iso(entity.updatedAt))), \(quote(entity.validFrom.map(iso))), \(quote(entity.validUntil.map(iso))), \(quote(entity.supersededByEntityID)), \(quote(json(entity.metadata))))
        """)
        try upsertEntityFTS(entity)
    }

    public func entity(id: String) throws -> GraphEntity? {
        let rows = try query(sql: "SELECT id, graph_id, name, stable_key, entity_kind, scope, canonical_class_id, aliases_json, summary, confidence, status, created_at, updated_at, valid_from, valid_until, superseded_by_entity_id, metadata_json FROM graph_entities WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeEntity(row)
    }

    public func entity(stableKey: String, graphID: String) throws -> GraphEntity? {
        let rows = try query(sql: "SELECT id, graph_id, name, stable_key, entity_kind, scope, canonical_class_id, aliases_json, summary, confidence, status, created_at, updated_at, valid_from, valid_until, superseded_by_entity_id, metadata_json FROM graph_entities WHERE graph_id = \(quote(graphID)) AND stable_key = \(quote(stableKey)) LIMIT 1")
        guard let row = rows.first else { return nil }
        return try decodeEntity(row)
    }

    public func entities(graphID: String, scope: GraphScope? = nil, entityKind: GraphEntityKind? = nil) throws -> [GraphEntity] {
        var conditions = ["graph_id = \(quote(graphID))"]
        if let scope { conditions.append("scope = \(quote(scope.rawValue))") }
        if let entityKind { conditions.append("entity_kind = \(quote(entityKind.rawValue))") }
        return try query(sql: "SELECT id, graph_id, name, stable_key, entity_kind, scope, canonical_class_id, aliases_json, summary, confidence, status, created_at, updated_at, valid_from, valid_until, superseded_by_entity_id, metadata_json FROM graph_entities WHERE \(conditions.joined(separator: " AND ")) ORDER BY name").map(decodeEntity)
    }

    public func upsert(statement: GraphStatement) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_statements
        (id, graph_id, subject_entity_id, predicate, object_entity_id, statement_text, edge_kind, valid_at, invalid_at, committed_at, reference_time, confidence, belief_status, justifications_json, source_episode_ids_json, invalidated_by_statement_id, supersedes_statement_ids_json, metadata_json)
        VALUES (\(quote(statement.id)), \(quote(statement.graphID)), \(quote(statement.subjectEntityID)), \(quote(statement.predicate.rawValue)), \(quote(statement.objectEntityID)), \(quote(statement.statementText)), \(quote(statement.edgeKind.rawValue)), \(quote(iso(statement.validAt))), \(quote(statement.invalidAt.map(iso))), \(quote(iso(statement.committedAt))), \(quote(statement.referenceTime.map(iso))), \(statement.confidence), \(quote(statement.beliefStatus.rawValue)), \(quote(json(statement.justifications))), \(quote(json(statement.sourceEpisodeIDs))), \(quote(statement.invalidatedByStatementID)), \(quote(json(statement.supersedesStatementIDs))), \(quote(json(statement.metadata))))
        """)
        try upsertStatementFTS(statement)
    }

    public func statement(id: String) throws -> GraphStatement? {
        let rows = try query(sql: "SELECT id, graph_id, subject_entity_id, predicate, object_entity_id, statement_text, edge_kind, valid_at, invalid_at, committed_at, reference_time, confidence, belief_status, justifications_json, source_episode_ids_json, invalidated_by_statement_id, supersedes_statement_ids_json, metadata_json FROM graph_statements WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeStatement(row)
    }

    public func statements(graphID: String, predicate: GraphPredicate? = nil, beliefStatus: GraphBeliefStatus = .active) throws -> [GraphStatement] {
        var conditions = ["graph_id = \(quote(graphID))", "belief_status = \(quote(beliefStatus.rawValue))", "invalid_at IS NULL"]
        if let predicate { conditions.append("predicate = \(quote(predicate.rawValue))") }
        return try query(sql: "SELECT id, graph_id, subject_entity_id, predicate, object_entity_id, statement_text, edge_kind, valid_at, invalid_at, committed_at, reference_time, confidence, belief_status, justifications_json, source_episode_ids_json, invalidated_by_statement_id, supersedes_statement_ids_json, metadata_json FROM graph_statements WHERE \(conditions.joined(separator: " AND ")) ORDER BY committed_at DESC").map(decodeStatement)
    }

    public func upsert(ontologyClass: GraphOntologyClass) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_ontology_classes
        (id, graph_id, class_entity_id, class_id, display_name, layer, domain, lifecycle_status, description, created_at, updated_at, metadata_json)
        VALUES (\(quote(ontologyClass.id)), \(quote(ontologyClass.graphID)), \(quote(ontologyClass.classEntityID)), \(quote(ontologyClass.classID)), \(quote(ontologyClass.displayName)), \(ontologyClass.layer), \(quote(ontologyClass.domain)), \(quote(ontologyClass.lifecycleStatus.rawValue)), \(quote(ontologyClass.description)), \(quote(iso(ontologyClass.createdAt))), \(quote(iso(ontologyClass.updatedAt))), \(quote(json(ontologyClass.metadata))))
        """)
    }

    public func ontologyClasses(graphID: String) throws -> [GraphOntologyClass] {
        try query(sql: "SELECT id, graph_id, class_entity_id, class_id, display_name, layer, domain, lifecycle_status, description, created_at, updated_at, metadata_json FROM graph_ontology_classes WHERE graph_id = \(quote(graphID)) ORDER BY layer, class_id").map(decodeOntologyClass)
    }

    public func upsert(anomaly: GraphAnomaly) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_anomalies
        (id, graph_id, anomaly_type, statement_id, related_statement_ids_json, severity, status, detected_at, resolved_at, resolution_json, metadata_json)
        VALUES (\(quote(anomaly.id)), \(quote(anomaly.graphID)), \(quote(anomaly.anomalyType.rawValue)), \(quote(anomaly.statementID)), \(quote(json(anomaly.relatedStatementIDs))), \(quote(anomaly.severity.rawValue)), \(quote(anomaly.status.rawValue)), \(quote(iso(anomaly.detectedAt))), \(quote(anomaly.resolvedAt.map(iso))), \(quote(json(anomaly.resolution))), \(quote(json(anomaly.metadata))))
        """)
    }

    public func anomaly(id: String) throws -> GraphAnomaly? {
        let rows = try query(sql: "SELECT id, graph_id, anomaly_type, statement_id, related_statement_ids_json, severity, status, detected_at, resolved_at, resolution_json, metadata_json FROM graph_anomalies WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeAnomaly(row)
    }

    public func upsert(job: GraphJobV3) throws {
        try execute("""
        INSERT OR REPLACE INTO graph_jobs_v3
        (id, graph_id, type, status, priority, payload_json, attempt_count, max_attempts, created_at, updated_at, next_run_at, started_at, finished_at, error_code, error_message, metadata_json)
        VALUES (\(quote(job.id)), \(quote(job.graphID)), \(quote(job.type.rawValue)), \(quote(job.status.rawValue)), \(job.priority), \(quote(json(job.payload))), \(job.attemptCount), \(job.maxAttempts), \(quote(iso(job.createdAt))), \(quote(iso(job.updatedAt))), \(quote(iso(job.nextRunAt))), \(quote(job.startedAt.map(iso))), \(quote(job.finishedAt.map(iso))), \(quote(job.errorCode)), \(quote(job.errorMessage)), \(quote(json(job.metadata))))
        """)
    }

    public func runnableJobs(graphID: String, at date: Date, limit: Int = 10) throws -> [GraphJobV3] {
        try query(sql: "SELECT id, graph_id, type, status, priority, payload_json, attempt_count, max_attempts, created_at, updated_at, next_run_at, started_at, finished_at, error_code, error_message, metadata_json FROM graph_jobs_v3 WHERE graph_id = \(quote(graphID)) AND status = \(quote(GraphJobV3Status.queued.rawValue)) AND next_run_at <= \(quote(iso(date))) ORDER BY priority DESC, next_run_at ASC LIMIT \(limit)").map(decodeJob)
    }

    public func job(id: String) throws -> GraphJobV3? {
        try query(sql: "SELECT id, graph_id, type, status, priority, payload_json, attempt_count, max_attempts, created_at, updated_at, next_run_at, started_at, finished_at, error_code, error_message, metadata_json FROM graph_jobs_v3 WHERE id = \(quote(id)) LIMIT 1").map(decodeJob).first
    }

    public func seedBaseOntology(graphID: String) throws {
        let specs: [(String, String, Int, String, GraphEntityKind)] = Self.baseOntologySpecs()
        for (classID, displayName, layer, domain, _) in specs {
            let entityID = "class-\(classID)"
            let entity = GraphEntity(
                id: entityID,
                graphID: graphID,
                name: displayName,
                stableKey: "\(GraphScope.publicScope.rawValue):\(GraphEntityKind.classNode.rawValue):\(classID)",
                entityKind: .classNode,
                scope: .publicScope,
                canonicalClassID: "class",
                summary: "Ontology class: \(displayName)",
                metadata: ["class_id": classID, "domain": domain]
            )
            try upsert(entity: entity)
            try upsert(ontologyClass: GraphOntologyClass(
                id: "ontology-\(classID)",
                graphID: graphID,
                classEntityID: entityID,
                classID: classID,
                displayName: displayName,
                layer: layer,
                domain: domain,
                description: "Seed ontology class \(displayName)"
            ))
        }
    }

    public func searchEntitiesFTS(query text: String, graphID: String, limit: Int) throws -> [GraphEntity] {
        let match = FTS5QuerySanitizer.sanitizeTerm(text)
        let ids = try query(sql: "SELECT entity_id FROM graph_entities_fts WHERE graph_entities_fts MATCH \(quote(match)) AND graph_id = \(quote(graphID)) LIMIT \(limit)").compactMap { $0.first }
        return try ids.compactMap { try entity(id: $0) }
    }

    public func searchStatementsFTS(query text: String, graphID: String, limit: Int) throws -> [GraphStatement] {
        let match = FTS5QuerySanitizer.sanitizeTerm(text)
        let ids = try query(sql: "SELECT statement_id FROM graph_statements_fts WHERE graph_statements_fts MATCH \(quote(match)) AND graph_id = \(quote(graphID)) LIMIT \(limit)").compactMap { $0.first }
        return try ids.compactMap { try statement(id: $0) }
    }

    public func searchEpisodesFTS(query text: String, graphID: String, limit: Int) throws -> [GraphEpisodeV3] {
        let match = FTS5QuerySanitizer.sanitizeTerm(text)
        let ids = try query(sql: "SELECT episode_id FROM graph_episodes_fts WHERE graph_episodes_fts MATCH \(quote(match)) AND graph_id = \(quote(graphID)) LIMIT \(limit)").compactMap { $0.first }
        return try ids.compactMap { try episode(id: $0) }
    }

    // MARK: - Agent Sessions

    public func upsertSession(_ session: AgentSession, preservingTitle: Bool = false) throws {
        // Keep metadata and paged messages in one transaction. Otherwise a
        // forced quit (or failed insert) after DELETE leaves an empty detail
        // view even though messages_json still contains the conversation.
        try withDatabaseLock {
            try execute("BEGIN IMMEDIATE;")
            do {
                try upsertSessionWithinTransaction(session, preservingTitle: preservingTitle)
                try execute("COMMIT;")
            } catch {
                try? execute("ROLLBACK;")
                throw error
            }
        }
    }

    private func upsertSessionWithinTransaction(_ session: AgentSession, preservingTitle: Bool) throws {
        try execute("""
        INSERT INTO agent_sessions
        (id, title, messages_json, message_count, created_at, updated_at, status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format)
        VALUES (\(quote(session.id)), \(quote(session.title)), \(quote(json(session.messages))), \(session.messages.count), \(quote(iso(session.createdAt))), \(quote(iso(session.updatedAt))), \(quote("")), \(quote(session.governance.kind.rawValue)), \(quote(json(session.governance.labels))), \(session.governance.isArchived ? 1 : 0), \(session.governance.isFlagged ? 1 : 0), \(quote(session.governance.archivedAt.map(iso))), \(quote(session.governance.deletedAt.map(iso))), \(quote(json(session.readState))), \(quote(session.governance.contentFormat.rawValue)))
        ON CONFLICT(id) DO UPDATE SET
            title = \(preservingTitle ? "agent_sessions.title" : "excluded.title"),
            messages_json = excluded.messages_json,
            message_count = excluded.message_count,
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            status = excluded.status,
            kind = excluded.kind,
            labels_json = excluded.labels_json,
            is_archived = excluded.is_archived,
            is_flagged = excluded.is_flagged,
            archived_at = excluded.archived_at,
            deleted_at = COALESCE(excluded.deleted_at, agent_sessions.deleted_at),
            read_state_json = excluded.read_state_json,
            content_format = excluded.content_format
        """)
        var messageStatements = ["DELETE FROM agent_session_messages WHERE session_id = \(quote(session.id))"]
        if !session.messages.isEmpty {
            let values = session.messages.enumerated().map { position, message in
                "(\(quote(session.id)), \(position), \(quote(message.id)), \(quote(json(message))))"
            }.joined(separator: ",")
            messageStatements.append("INSERT INTO agent_session_messages (session_id, position, message_id, message_json) VALUES \(values)")
        }
        try execute(messageStatements.joined(separator: ";"))
    }

    public func session(id: String) throws -> AgentSession? {
        let rows = try query(sql: "SELECT id, title, messages_json, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format FROM agent_sessions WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeSession(row)
    }

    public func sessionMetadata(id: String) throws -> AgentSession? {
        let rows = try query(sql: "SELECT id, title, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format FROM agent_sessions WHERE id = \(quote(id))")
        guard let row = rows.first else { return nil }
        return try decodeSessionMetadata(row)
    }

    public func sessionMessagePage(sessionID: String, beforePosition: Int? = nil, limit: Int = 50) throws -> AgentSessionMessagePage {
        let boundedLimit = min(max(limit, 1), 100)
        let beforeClause = beforePosition.map { "AND position < \($0)" } ?? ""
        let rows = try query(sql: """
        SELECT position, message_json
        FROM agent_session_messages
        WHERE session_id = \(quote(sessionID)) \(beforeClause)
        ORDER BY position DESC
        LIMIT \(boundedLimit + 1)
        """)
        let selectedRows = Array(rows.prefix(boundedLimit))
        let messages = try selectedRows.reversed().map { try decode(AgentMessage.self, $0[1]) }
        let nextCursor = rows.count > boundedLimit ? selectedRows.last.flatMap { Int($0[0]) } : nil
        return AgentSessionMessagePage(messages: messages, nextBeforePosition: nextCursor)
    }

    public func conversationSummaryState(sessionID: String) throws -> ConversationSummaryState? {
        let rows = try query(sql: "SELECT state_json FROM conversation_summary_states WHERE session_id = \(quote(sessionID)) LIMIT 1")
        guard let encoded = rows.first?.first else { return nil }
        return try decode(ConversationSummaryState.self, encoded)
    }

    public func conversationCompactionRecords(sessionID: String, limit: Int = 100) throws -> [ConversationCompactionRecord] {
        let boundedLimit = min(max(limit, 1), 1_000)
        return try query(sql: """
        SELECT record_json
        FROM conversation_compaction_records
        WHERE session_id = \(quote(sessionID))
        ORDER BY generation DESC
        LIMIT \(boundedLimit)
        """).map { try decode(ConversationCompactionRecord.self, $0[0]) }
    }

    public func commitConversationCompaction(
        state: ConversationSummaryState,
        record: ConversationCompactionRecord,
        expectedRevision: Int?
    ) throws -> Bool {
        try withDatabaseLock {
            do {
                try execute("BEGIN IMMEDIATE;")
                let stateJSON = quote(json(state))
                if let expectedRevision {
                    try execute("""
                    UPDATE conversation_summary_states
                    SET revision = \(state.revision), state_json = \(stateJSON), updated_at = \(quote(iso(state.generatedAt)))
                    WHERE session_id = \(quote(state.sessionID)) AND revision = \(expectedRevision)
                    """)
                    guard sqlite3_changes(db) == 1 else {
                        try execute("ROLLBACK;")
                        return false
                    }
                } else {
                    try execute("""
                    INSERT OR IGNORE INTO conversation_summary_states (session_id, revision, state_json, updated_at)
                    VALUES (\(quote(state.sessionID)), \(state.revision), \(stateJSON), \(quote(iso(state.generatedAt))))
                    """)
                    guard sqlite3_changes(db) == 1 else {
                        try execute("ROLLBACK;")
                        return false
                    }
                }
                try execute("""
                INSERT INTO conversation_compaction_records (id, session_id, generation, record_json, created_at)
                VALUES (\(quote(record.id)), \(quote(record.sessionID)), \(record.generation), \(quote(json(record))), \(quote(iso(record.completedAt))))
                """)
                try execute("COMMIT;")
                return true
            } catch {
                try? execute("ROLLBACK;")
                throw error
            }
        }
    }

    public func recentSessions(limit: Int = 50, includeArchived: Bool = true, includeDeleted: Bool = false) throws -> [AgentSession] {
        var conditions: [String] = []
        // Archive is no longer a product capability. Keep the stored is_archived
        // column for legacy compatibility, but do not hide sessions because of it.
        _ = includeArchived
        if !includeDeleted { conditions.append("deleted_at IS NULL") }
        let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        return try query(sql: "SELECT id, title, messages_json, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format FROM agent_sessions \(whereClause) ORDER BY updated_at DESC LIMIT \(limit)").map(decodeSession)
    }

    public func recentSessionMetadata(limit: Int = 50, includeDeleted: Bool = false) throws -> [AgentSession] {
        var conditions: [String] = []
        if !includeDeleted { conditions.append("deleted_at IS NULL") }
        let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        return try query(sql: "SELECT id, title, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format FROM agent_sessions \(whereClause) ORDER BY updated_at DESC LIMIT \(limit)")
            .map(decodeSessionMetadata)
    }

    public func sessionMetadataPage(
        status: AgentSessionStatus? = nil,
        labelID: String? = nil,
        searchText: String? = nil,
        beforeUpdatedAt: Date? = nil,
        afterID: String? = nil,
        limit: Int = 50
    ) throws -> [AgentSessionMetadataRecord] {
        var conditions = ["deleted_at IS NULL"]
        if let labelID {
            conditions.append("EXISTS (SELECT 1 FROM json_each(agent_sessions.labels_json) WHERE json_extract(json_each.value, '$.id') = \(quote(labelID)))")
        }
        if let searchText, !searchText.isEmpty {
            let pattern = quote("%\(searchText)%")
            conditions.append("(title LIKE \(pattern) COLLATE NOCASE OR messages_json LIKE \(pattern) COLLATE NOCASE)")
        }
        if let beforeUpdatedAt, let afterID {
            let updatedAt = quote(iso(beforeUpdatedAt))
            conditions.append("(updated_at < \(updatedAt) OR (updated_at = \(updatedAt) AND id > \(quote(afterID))))")
        }
        let boundedLimit = min(max(limit, 1), 101)
        return try query(sql: """
        SELECT id, title, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format, message_count
        FROM agent_sessions
        WHERE \(conditions.joined(separator: " AND "))
        ORDER BY updated_at DESC, id ASC
        LIMIT \(boundedLimit)
        """).map { row in
            AgentSessionMetadataRecord(session: try decodeSessionMetadata(Array(row.dropLast())), messageCount: Int(row.last ?? "0") ?? 0)
        }
    }

    public func sessionMessageCounts(includeDeleted: Bool = false) throws -> [String: Int] {
        let whereClause = includeDeleted ? "" : "WHERE deleted_at IS NULL"
        let rows = try query(sql: "SELECT id, message_count FROM agent_sessions \(whereClause)")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0], Int($0[1]) ?? 0) })
    }

    /// Per-session message IDs (source of truth for per-message index coverage).
    /// Includes every non-deleted session, including sessions with no messages.
    public func sessionMessageIDs(includeDeleted: Bool = false) throws -> [String: [String]] {
        let whereClause = includeDeleted ? "" : "WHERE deleted_at IS NULL"
        var result: [String: [String]] = Dictionary(
            uniqueKeysWithValues: try sessionMessageCounts(includeDeleted: includeDeleted).keys.map { ($0, [String]()) }
        )
        let rows = try query(sql: """
        SELECT s.id, json_group_array(json_extract(m.value, '$.id'))
        FROM agent_sessions AS s, json_each(s.messages_json) AS m
        \(whereClause)
        GROUP BY s.id
        """)
        for row in rows {
            guard row.count >= 2,
                  let data = row[1].data(using: .utf8),
                  let ids = try? JSONSerialization.jsonObject(with: data) as? [String] else { continue }
            result[row[0]] = ids
        }
        return result
    }

    public func sessionMessageCount(id: String) throws -> Int? {
        try query(sql: "SELECT message_count FROM agent_sessions WHERE id = \(quote(id)) LIMIT 1")
            .first?.first.flatMap(Int.init)
    }

    public func sessionMetadataSummary() throws -> AgentSessionMetadataSummary {
        let totalCount = Int(try query(sql: "SELECT COUNT(*) FROM agent_sessions WHERE deleted_at IS NULL").first?.first ?? "0") ?? 0
        let countsByLabelID = Dictionary(uniqueKeysWithValues: try query(sql: """
        SELECT json_extract(label.value, '$.id'), COUNT(*)
        FROM agent_sessions, json_each(agent_sessions.labels_json) AS label
        WHERE agent_sessions.deleted_at IS NULL
          AND json_extract(label.value, '$.id') IS NOT NULL
        GROUP BY json_extract(label.value, '$.id')
        """).map { ($0[0], Int($0[1]) ?? 0) })
        return AgentSessionMetadataSummary(
            totalCount: totalCount,
            countsByStatusRawValue: [:],
            countsByLabelID: countsByLabelID
        )
    }

    public func sessions(status: AgentSessionStatus? = nil, labelID: String? = nil, archived: Bool? = nil, includeDeleted: Bool = false, limit: Int = 100) throws -> [AgentSession] {
        var conditions: [String] = []
        if let archived { conditions.append("is_archived = \(archived ? 1 : 0)") }
        if !includeDeleted { conditions.append("deleted_at IS NULL") }
        let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        let sessions = try query(sql: "SELECT id, title, messages_json, created_at, updated_at, '' AS status, kind, labels_json, is_archived, is_flagged, archived_at, deleted_at, read_state_json, content_format FROM agent_sessions \(whereClause) ORDER BY updated_at DESC LIMIT \(limit)").map(decodeSession)
        guard let labelID else { return sessions }
        return sessions.filter { session in session.governance.labels.contains { $0.id == labelID } }
    }

    /// 标题更新不重写正文或治理元数据；可比较原标题以保留生成期间的手动改名。
    public func updateSessionTitle(sessionID: String, title: String, expectedTitle: String? = nil, updatedAt: Date = Date()) throws -> Bool {
        try withDatabaseLock {
            let expected = expectedTitle.map { " AND title = \(quote($0))" } ?? ""
            try execute("""
            UPDATE agent_sessions
            SET title = \(quote(title)), updated_at = \(quote(iso(updatedAt)))
            WHERE id = \(quote(sessionID)) AND deleted_at IS NULL\(expected)
            """)
            return sqlite3_changes(db) == 1
        }
    }

    public func updateSessionGovernance(sessionID: String, governance: AgentSessionGovernanceMetadata, updatedAt: Date = Date()) throws {
        try execute("""
        UPDATE agent_sessions
        SET status = \(quote("")), labels_json = \(quote(json(governance.labels))), is_archived = \(governance.isArchived ? 1 : 0), is_flagged = \(governance.isFlagged ? 1 : 0), archived_at = \(quote(governance.archivedAt.map(iso))), deleted_at = \(quote(governance.deletedAt.map(iso))), content_format = \(quote(governance.contentFormat.rawValue)), updated_at = \(quote(iso(updatedAt)))
        WHERE id = \(quote(sessionID))
        """)
    }

    public func compareAndSetSessionStatus(
        sessionID: String,
        statusRaw: String,
        expectedUpdatedAt: Date,
        updatedAt: Date = Date()
    ) throws -> Bool {
        try withDatabaseLock {
            try execute("""
            UPDATE agent_sessions
            SET status = \(quote(statusRaw)), updated_at = \(quote(iso(updatedAt)))
            WHERE id = \(quote(sessionID))
              AND deleted_at IS NULL
              AND updated_at = \(quote(iso(expectedUpdatedAt)))
            """)
            return sqlite3_changes(db) == 1
        }
    }

    public func updateSessionReadState(sessionID: String, readState: SessionReadState) throws {
        try execute("""
        UPDATE agent_sessions
        SET read_state_json = \(quote(json(readState)))
        WHERE id = \(quote(sessionID))
        """)
    }

    public func deleteSession(id: String, deletedAt: Date = Date()) throws {
        try execute("""
        UPDATE agent_sessions
        SET deleted_at = COALESCE(deleted_at, \(quote(iso(deletedAt)))), updated_at = \(quote(iso(deletedAt)))
        WHERE id = \(quote(id));
        """)
    }

    /// Permanently removes every conversation and its session-owned records.
    /// Graph entities and other non-session product data are left unchanged.
    @discardableResult
    public func purgeAllSessionData() throws -> [String] {
        try withDatabaseLock {
            let sessionIDs = try query(sql: "SELECT id FROM agent_sessions;").compactMap(\.first)
            do {
                try execute("""
                BEGIN IMMEDIATE;
                DELETE FROM note_search_fts;
                DELETE FROM note_search_docs;
                DELETE FROM note_projection_claims;
                DELETE FROM note_projection_tombstones;
                DELETE FROM notes;
                DELETE FROM session_background_tasks;
                DELETE FROM agent_events;
                DELETE FROM agent_audit_events;
                DELETE FROM agent_pending_approvals;
                DELETE FROM agent_runs;
                DELETE FROM conversation_compaction_records;
                DELETE FROM conversation_summary_states;
                DELETE FROM session_pending_plans;
                DELETE FROM session_branch_records;
                DELETE FROM agent_session_messages;
                DELETE FROM agent_sessions;
                COMMIT;
                """)
            } catch {
                try? execute("ROLLBACK;")
                throw error
            }
            return sessionIDs
        }
    }

    public func restoreSession(id: String, restoredAt: Date = Date()) throws {
        try execute("""
        UPDATE agent_sessions SET deleted_at = NULL, updated_at = \(quote(iso(restoredAt)))
        WHERE id = \(quote(id));
        """)
    }

    // MARK: - Note Projection

    public func upsertNote(_ note: NoteRecord) throws {
        try execute("""
        INSERT INTO notes
        (id, session_id, source_message_id, title, body, content_format, content_hash, source_updated_at, created_at, updated_at,
         index_version, projection_status, indexed_at, failure_count, next_retry_at, last_error_code, origin_kind,
         import_item_id, import_source_id, source_kind, source_identity, external_id, relative_path, source_created_at,
         lease_owner, lease_expires_at, import_hierarchy, import_parent_identity)
        VALUES (\(quote(note.id)), \(quote(note.sessionID)), \(quote(note.sourceMessageID)), \(quote(note.title)),
         \(quote(note.body)), \(quote(note.format.rawValue)), \(quote(note.contentHash)), \(quote(iso(note.sourceUpdatedAt))), \(quote(iso(note.createdAt))),
         \(quote(iso(note.updatedAt))), \(note.indexVersion), \(quote(note.projectionStatus.rawValue)),
         \(quote(note.indexedAt.map(iso))), \(note.failureCount), \(quote(note.nextRetryAt.map(iso))),
         \(quote(note.lastErrorCode)), \(quote(note.originKind.rawValue)), \(quote(note.importItemID)),
         \(quote(note.importSourceID)), \(quote(note.sourceKind)), \(quote(note.sourceIdentity)), \(quote(note.externalID)),
         \(quote(note.relativePath)), \(quote(note.sourceCreatedAt.map(iso))), \(quote(note.leaseOwner)),
         \(quote(note.leaseExpiresAt.map(iso))), \(quote(json(note.importHierarchy))), \(quote(note.importParentIdentity)))
        ON CONFLICT(session_id) DO UPDATE SET
          source_message_id=excluded.source_message_id, title=excluded.title, body=excluded.body, content_format=excluded.content_format,
          content_hash=excluded.content_hash, source_updated_at=excluded.source_updated_at, updated_at=excluded.updated_at,
          index_version=excluded.index_version, projection_status=excluded.projection_status, indexed_at=excluded.indexed_at,
          failure_count=excluded.failure_count, next_retry_at=excluded.next_retry_at, last_error_code=excluded.last_error_code,
          origin_kind=excluded.origin_kind, import_item_id=COALESCE(excluded.import_item_id, notes.import_item_id),
          import_source_id=COALESCE(excluded.import_source_id, notes.import_source_id),
          source_kind=COALESCE(excluded.source_kind, notes.source_kind),
          source_identity=COALESCE(excluded.source_identity, notes.source_identity),
          external_id=COALESCE(excluded.external_id, notes.external_id),
          relative_path=COALESCE(excluded.relative_path, notes.relative_path),
          source_created_at=COALESCE(excluded.source_created_at, notes.source_created_at),
          lease_owner=excluded.lease_owner, lease_expires_at=excluded.lease_expires_at,
          import_hierarchy=excluded.import_hierarchy, import_parent_identity=excluded.import_parent_identity;
        DELETE FROM note_projection_tombstones WHERE session_id = \(quote(note.sessionID));
        """)
    }

    public func note(id: String) throws -> NoteRecord? {
        try noteRows(whereClause: "id = \(quote(id))", limit: 1).first
    }

    public func note(sessionID: String) throws -> NoteRecord? {
        try noteRows(whereClause: "session_id = \(quote(sessionID))", limit: 1).first
    }

    public func notes(ids: [String]) throws -> [NoteRecord] {
        guard !ids.isEmpty else { return [] }
        return try noteRows(whereClause: "id IN (\(ids.map(quote).joined(separator: ",")))", limit: ids.count)
    }

    public func deleteNote(sessionID: String, deletedAt: Date = Date()) throws {
        try execute("""
        INSERT OR REPLACE INTO note_projection_tombstones(note_id, session_id, deleted_at)
        SELECT id, session_id, \(quote(iso(deletedAt))) FROM notes WHERE session_id = \(quote(sessionID));
        DELETE FROM note_search_fts WHERE note_id IN (SELECT note_id FROM note_search_docs WHERE session_id = \(quote(sessionID)));
        DELETE FROM note_search_docs WHERE session_id = \(quote(sessionID));
        DELETE FROM notes WHERE session_id = \(quote(sessionID));
        """)
    }

    public func isNoteDeleted(id: String) throws -> Bool {
        try !query(sql: "SELECT 1 FROM note_projection_tombstones WHERE note_id = \(quote(id)) LIMIT 1").isEmpty
    }

    public func attachNoteImportMetadata(sessionID: String, metadata: NoteImportProjectionMetadata) throws {
        try execute("""
        UPDATE notes SET origin_kind = 'imported', import_item_id = \(quote(metadata.itemID)),
          import_source_id = \(quote(metadata.sourceID)), source_kind = \(quote(metadata.sourceKind)),
          source_identity = \(quote(metadata.sourceIdentity)), external_id = \(quote(metadata.externalID)),
          relative_path = \(quote(metadata.relativePath)), source_created_at = \(quote(metadata.sourceCreatedAt.map(iso))),
          content_format = \(quote(metadata.contentFormat.rawValue)),
          import_hierarchy = \(quote(json(metadata.hierarchy))),
          import_parent_identity = \(quote(metadata.parentSourceIdentity)),
          index_version = 0, indexed_at = NULL, projection_status = 'projected'
        WHERE session_id = \(quote(sessionID));
        """)
    }

    public func noteProjectionCandidates(afterSessionID: String? = nil, limit: Int = 25) throws -> [NoteProjectionCandidate] {
        let cursor = afterSessionID.map { "AND s.id > \(quote($0))" } ?? ""
        return try query(sql: """
        SELECT s.id, s.title, m.message_id, m.message_json, s.created_at, s.updated_at
        FROM agent_sessions s
        JOIN agent_session_messages m ON m.session_id = s.id AND m.position = 0
        LEFT JOIN notes n ON n.session_id = s.id
        WHERE s.kind = 'note' AND s.deleted_at IS NULL \(cursor)
          AND (n.session_id IS NULL OR n.source_message_id != m.message_id OR n.title != s.title
               OR n.source_updated_at != s.updated_at OR n.projection_status IN ('failed', 'cleanup_required'))
        ORDER BY s.id ASC LIMIT \(min(max(limit, 1), 100))
        """).map { row in
            NoteProjectionCandidate(
                sessionID: row[0], title: row[1], sourceMessageID: row[2], messageJSON: row[3],
                createdAt: try date(row[4]), updatedAt: try date(row[5])
            )
        }
    }

    public func claimNoteProjection(sessionID: String, owner: String, now: Date = Date(), leaseDuration: TimeInterval = 120) throws -> Bool {
        try withDatabaseLock {
            try execute("""
            INSERT INTO note_projection_claims(session_id, lease_owner, lease_expires_at, updated_at)
            VALUES (\(quote(sessionID)), \(quote(owner)), \(quote(iso(now.addingTimeInterval(leaseDuration)))), \(quote(iso(now))))
            ON CONFLICT(session_id) DO UPDATE SET lease_owner=excluded.lease_owner,
              lease_expires_at=excluded.lease_expires_at, updated_at=excluded.updated_at
            WHERE note_projection_claims.lease_expires_at <= \(quote(iso(now))) OR note_projection_claims.lease_owner = \(quote(owner));
            """)
            return sqlite3_changes(db) == 1
        }
    }

    public func releaseNoteProjection(sessionID: String, owner: String) throws {
        try execute("DELETE FROM note_projection_claims WHERE session_id = \(quote(sessionID)) AND lease_owner = \(quote(owner));")
    }

    public func orphanedNoteSessionIDs(limit: Int = 25) throws -> [String] {
        try query(sql: """
        SELECT n.session_id FROM notes n LEFT JOIN agent_sessions s ON s.id = n.session_id
        WHERE s.id IS NULL OR s.deleted_at IS NOT NULL OR s.kind != 'note'
        ORDER BY n.session_id ASC LIMIT \(min(max(limit, 1), 100))
        """).compactMap(\.first)
    }

    public func notesNeedingIndex(version: Int, limit: Int = 25) throws -> [NoteRecord] {
        try noteRows(whereClause: "projection_status != 'failed' AND (index_version != \(version) OR indexed_at IS NULL OR id NOT IN (SELECT note_id FROM note_search_docs)) ORDER BY updated_at ASC", limit: min(max(limit, 1), 100))
    }

    public func upsertNoteSearchDocument(_ note: NoteRecord, indexedText: String, indexVersion: Int, indexedAt: Date = Date()) throws {
        try withDatabaseLock {
            try execute("BEGIN IMMEDIATE;")
            do {
                try execute("""
                INSERT INTO note_search_docs(note_id, session_id, title, body, created_at, updated_at, origin_kind,
                  source_kind, projection_status, content_hash, index_version)
                VALUES (\(quote(note.id)), \(quote(note.sessionID)), \(quote(note.title)), \(quote(note.body)),
                  \(quote(iso(note.createdAt))), \(quote(iso(note.sourceUpdatedAt))), \(quote(note.originKind.rawValue)),
                  \(quote(note.sourceKind)), 'indexed', \(quote(note.contentHash)), \(indexVersion))
                ON CONFLICT(note_id) DO UPDATE SET session_id=excluded.session_id, title=excluded.title, body=excluded.body,
                  created_at=excluded.created_at, updated_at=excluded.updated_at, origin_kind=excluded.origin_kind,
                  source_kind=excluded.source_kind, projection_status=excluded.projection_status,
                  content_hash=excluded.content_hash, index_version=excluded.index_version;
                DELETE FROM note_search_fts WHERE note_id = \(quote(note.id));
                INSERT INTO note_search_fts(note_id, title, body, indexed_text)
                  VALUES (\(quote(note.id)), \(quote(note.title)), \(quote(note.body)), \(quote(indexedText)));
                UPDATE notes SET index_version = \(indexVersion), projection_status = 'indexed',
                  indexed_at = \(quote(iso(indexedAt))), updated_at = \(quote(iso(indexedAt))),
                  failure_count = 0, next_retry_at = NULL, last_error_code = NULL
                WHERE id = \(quote(note.id));
                """)
                try execute("COMMIT;")
            } catch {
                try? execute("ROLLBACK;")
                throw error
            }
        }
    }

    public func searchNotes(matchQuery: String?, matchedTerms: [String], startDate: Date?, endDate: Date?, originKind: NoteOriginKind?, page: Int, pageSize: Int) throws -> NoteSearchPage {
        var filters: [String] = []
        if let startDate { filters.append("d.updated_at >= \(quote(iso(startDate)))") }
        if let endDate { filters.append("d.updated_at < \(quote(iso(endDate)))") }
        if let originKind { filters.append("d.origin_kind = \(quote(originKind.rawValue))") }
        let whereFilter = filters.isEmpty ? "" : " AND " + filters.joined(separator: " AND ")
        let countSQL: String
        let rowsSQL: String
        let offset = (page - 1) * pageSize
        if let matchQuery, !matchQuery.isEmpty {
            countSQL = "SELECT COUNT(*) FROM note_search_fts f JOIN note_search_docs d ON d.note_id=f.note_id WHERE note_search_fts MATCH \(quote(matchQuery))\(whereFilter)"
            rowsSQL = """
            SELECT d.note_id, d.session_id, d.title, snippet(note_search_fts, 2, '', '', '...', 32), d.body,
                   -bm25(note_search_fts, 0.0, 5.0, 1.0, 0.5), d.created_at, d.updated_at,
                   d.origin_kind, d.source_kind, d.projection_status
            FROM note_search_fts f JOIN note_search_docs d ON d.note_id=f.note_id
            WHERE note_search_fts MATCH \(quote(matchQuery))\(whereFilter)
            ORDER BY bm25(note_search_fts, 0.0, 5.0, 1.0, 0.5) ASC, d.updated_at DESC, d.note_id ASC
            LIMIT \(pageSize) OFFSET \(offset)
            """
        } else {
            let plainWhere = filters.isEmpty ? "" : " WHERE " + filters.map { $0.replacingOccurrences(of: "d.", with: "") }.joined(separator: " AND ")
            countSQL = "SELECT COUNT(*) FROM note_search_docs\(plainWhere)"
            rowsSQL = """
            SELECT d.note_id, d.session_id, d.title, substr(d.body, 1, 240), d.body, 0, d.created_at, d.updated_at,
                   d.origin_kind, d.source_kind, d.projection_status
            FROM note_search_docs d\(filters.isEmpty ? "" : " WHERE " + filters.joined(separator: " AND "))
            ORDER BY d.updated_at DESC, d.note_id ASC LIMIT \(pageSize) OFFSET \(offset)
            """
        }
        let total = Int(try query(sql: countSQL).first?.first ?? "0") ?? 0
        let records = try query(sql: rowsSQL).map { row in
            guard let origin = NoteOriginKind(rawValue: row[8]), let status = NoteProjectionStatus(rawValue: row[10]) else {
                throw SQLiteGraphKernelStoreError.decodeFailed("Invalid note search row")
            }
            return NoteSearchHit(noteID: row[0], sessionID: row[1], title: row[2],
                snippet: Self.noteSnippet(body: row[4], fallback: row[3], matchedTerms: matchedTerms),
                matchedTerms: matchedTerms, relevance: Double(row[5]) ?? 0, createdAt: try date(row[6]),
                updatedAt: try date(row[7]), originKind: origin, sourceKind: nilIfEmpty(row[9]), projectionStatus: status)
        }
        let health: NoteSearchHealthStatus = (try notesNeedingIndex(version: 1, limit: 1)).isEmpty ? .available : .backfilling
        return NoteSearchPage(records: records, totalItems: total, health: health)
    }

    private static func noteSnippet(body: String, fallback: String, matchedTerms: [String], limit: Int = 240) -> String {
        guard let range = matchedTerms.lazy.compactMap({ body.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }).first else {
            return String(fallback.prefix(limit))
        }
        let matchOffset = body.distance(from: body.startIndex, to: range.lowerBound)
        let startOffset = max(0, matchOffset - limit / 3)
        let endOffset = min(body.count, startOffset + limit)
        let start = body.index(body.startIndex, offsetBy: startOffset)
        let end = body.index(body.startIndex, offsetBy: endOffset)
        return String(body[start..<end])
    }

    private func noteRows(whereClause: String, limit: Int) throws -> [NoteRecord] {
        try query(sql: """
        SELECT id, session_id, source_message_id, title, body, content_hash, source_updated_at, created_at, updated_at,
               index_version, projection_status, indexed_at, failure_count, next_retry_at, last_error_code, origin_kind,
               import_item_id, import_source_id, source_kind, source_identity, external_id, relative_path,
               source_created_at, lease_owner, lease_expires_at, import_hierarchy, import_parent_identity, content_format
        FROM notes WHERE \(whereClause) LIMIT \(max(limit, 0))
        """).map(decodeNote)
    }

    private func decodeNote(_ row: [String]) throws -> NoteRecord {
        guard row.count == 28,
              let status = NoteProjectionStatus(rawValue: row[10]), let origin = NoteOriginKind(rawValue: row[15]) else {
            throw SQLiteGraphKernelStoreError.decodeFailed("Invalid note projection row")
        }
        func optional(_ index: Int) -> String? { row[index].isEmpty ? nil : row[index] }
        let format = NoteContentFormat(rawValue: row[27]) ?? .markdown
        return NoteRecord(
            id: row[0], sessionID: row[1], sourceMessageID: row[2], title: row[3], body: row[4], format: format, contentHash: row[5],
            sourceUpdatedAt: try date(row[6]), createdAt: try date(row[7]), updatedAt: try date(row[8]),
            indexVersion: Int(row[9]) ?? 0, projectionStatus: status, indexedAt: try optionalDate(row[11]),
            failureCount: Int(row[12]) ?? 0, nextRetryAt: try optionalDate(row[13]), lastErrorCode: optional(14),
            originKind: origin, importItemID: optional(16), importSourceID: optional(17), sourceKind: optional(18),
            sourceIdentity: optional(19), externalID: optional(20), relativePath: optional(21),
            sourceCreatedAt: try optionalDate(row[22]), leaseOwner: optional(23), leaseExpiresAt: try optionalDate(row[24]),
            importHierarchy: try decode([String].self, row[25].isEmpty ? "[]" : row[25]),
            importParentIdentity: optional(26)
        )
    }

    public func upsertSessionBackgroundTask(_ task: PersistedSessionBackgroundTask) throws {
        try execute("""
        INSERT OR REPLACE INTO session_background_tasks
        (id, session_id, kind, title, detail, status, created_at, updated_at, error_message, payload_json)
        VALUES (\(quote(task.id)), \(quote(task.sessionID)), \(quote(task.kind)), \(quote(task.title)), \(quote(task.detail)), \(quote(task.status.rawValue)), \(quote(iso(task.createdAt))), \(quote(iso(task.updatedAt))), \(quote(task.errorMessage)), \(quote(task.payloadJSON)))
        """)
    }

    public func sessionBackgroundTasks(sessionID: String, limit: Int? = nil) throws -> [PersistedSessionBackgroundTask] {
        let limitClause = limit.map { " LIMIT \($0)" } ?? ""
        return try query(sql: "SELECT id, session_id, kind, title, detail, status, created_at, updated_at, error_message, payload_json FROM session_background_tasks WHERE session_id = \(quote(sessionID)) ORDER BY created_at DESC\(limitClause)")
            .map(decodeSessionBackgroundTask)
    }

    public func deleteSessionBackgroundTask(sessionID: String, taskID: String) throws {
        try execute("DELETE FROM session_background_tasks WHERE session_id = \(quote(sessionID)) AND id = \(quote(taskID));")
    }

    public func deleteSessionBackgroundTasks(sessionID: String) throws {
        try execute("DELETE FROM session_background_tasks WHERE session_id = \(quote(sessionID));")
    }

    private func decodeSessionBackgroundTask(_ row: [String]) throws -> PersistedSessionBackgroundTask {
        PersistedSessionBackgroundTask(
            id: row[0],
            sessionID: row[1],
            kind: row[2],
            title: row[3],
            detail: row[4],
            status: PersistedSessionBackgroundTaskStatus(rawValue: row[5]) ?? .failed,
            createdAt: try date(row[6]),
            updatedAt: try date(row[7]),
            errorMessage: nilIfEmpty(row[8]),
            payloadJSON: row[9].isEmpty ? "{}" : row[9]
        )
    }

    private func decodeSession(_ row: [String]) throws -> AgentSession {
        let governance = AgentSessionGovernanceMetadata(
            status: .todo,
            kind: AgentSessionKind(rawValue: row[safe: 6] ?? "chat") ?? .chat,
            labels: try decode([AgentSessionLabel].self, row[safe: 7] ?? "[]"),
            isArchived: (Int(row[safe: 8] ?? "0") ?? 0) != 0,
            isFlagged: (Int(row[safe: 9] ?? "0") ?? 0) != 0,
            archivedAt: try optionalDate(row[safe: 10] ?? ""),
            deletedAt: try optionalDate(row[safe: 11] ?? ""),
            contentFormat: NoteContentFormat(rawValue: row[safe: 13] ?? "") ?? .markdown
        )
        let readStateJSON = row[safe: 12] ?? "{}"
        let readState = try decodeSessionReadState(readStateJSON, fallbackUpdatedAt: try date(row[4]))
        return AgentSession(
            id: row[0], title: row[1],
            messages: try decode([AgentMessage].self, row[2]),
            createdAt: try date(row[3]), updatedAt: try date(row[4]),
            governance: governance,
            readState: readState
        )
    }

    private func decodeSessionMetadata(_ row: [String]) throws -> AgentSession {
        let updatedAt = try date(row[3])
        let governance = AgentSessionGovernanceMetadata(
            status: .todo,
            kind: AgentSessionKind(rawValue: row[safe: 5] ?? "chat") ?? .chat,
            labels: try decode([AgentSessionLabel].self, row[safe: 6] ?? "[]"),
            isArchived: (Int(row[safe: 7] ?? "0") ?? 0) != 0,
            isFlagged: (Int(row[safe: 8] ?? "0") ?? 0) != 0,
            archivedAt: try optionalDate(row[safe: 9] ?? ""),
            deletedAt: try optionalDate(row[safe: 10] ?? ""),
            contentFormat: NoteContentFormat(rawValue: row[safe: 12] ?? "") ?? .markdown
        )
        return AgentSession(
            id: row[0],
            title: row[1],
            messages: [],
            createdAt: try date(row[2]),
            updatedAt: updatedAt,
            governance: governance,
            readState: try decodeSessionReadState(row[safe: 11] ?? "{}", fallbackUpdatedAt: updatedAt)
        )
    }

    private func decodeSessionReadState(_ rawValue: String, fallbackUpdatedAt: Date) throws -> SessionReadState {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}" else { return .initial(updatedAt: fallbackUpdatedAt) }
        return try decode(SessionReadState.self, trimmed)
    }

    // MARK: - Agent Runs & Events

    public func upsert(run: AgentRun) throws {
        try execute("""
        INSERT OR REPLACE INTO agent_runs
        (id, session_id, group_id, status, started_at, completed_at, model, metadata_json)
        VALUES (\(quote(run.id)), \(quote(run.sessionID)), \(quote(run.groupID)), \(quote(run.status.rawValue)), \(quote(iso(run.startedAt))), \(quote(run.completedAt.map(iso))), \(quote(run.model)), \(quote(json(run.metadata))))
        """)
    }

    public func append(event: PersistedAgentEvent) throws {
        let seqStr = event.sequence.map(String.init) ?? "NULL"
        try execute("""
        INSERT INTO agent_events
        (id, run_id, session_id, kind, payload_json, sequence, created_at)
        VALUES (\(quote(event.id)), \(quote(event.runID)), \(quote(event.sessionID)), \(quote(event.kind.rawValue)), \(quote(event.payloadJSON)), \(seqStr), \(quote(iso(event.createdAt))))
        """)
    }

    public func run(id: String) throws -> AgentRun? {
        let rows = try query(sql: "SELECT id, session_id, group_id, status, started_at, completed_at, model, metadata_json FROM agent_runs WHERE id = \(quote(id)) LIMIT 1")
        guard let row = rows.first else { return nil }
        return try decodeAgentRun(row)
    }

    public func events(runID: String, limit: Int? = 100) throws -> [PersistedAgentEvent] {
        let limitClause = limit.map { " LIMIT \($0)" } ?? ""
        return try query(sql: """
        SELECT id, run_id, session_id, sequence, kind, payload_json, created_at
        FROM agent_events WHERE run_id = \(quote(runID)) AND kind != \(quote(AgentEventKind.sessionStatusChanged.rawValue))
        ORDER BY sequence ASC, created_at ASC\(limitClause)
        """).map(decodePersistedAgentEvent)
    }

    public func deleteToolCallEvents(runID: String) throws {
        try execute("DELETE FROM agent_events WHERE run_id = \(quote(runID)) AND kind != \(quote(AgentEventKind.sessionStatusChanged.rawValue)) AND kind IN (\(toolEventKindsSQL));")
    }

    private func deleteCompletedToolCallEvents() throws {
        let terminalStatuses = [AgentRunStatus.completed, .failed, .cancelled]
            .map { quote($0.rawValue) }
            .joined(separator: ", ")
        try execute("""
        DELETE FROM agent_events
        WHERE kind IN (\(toolEventKindsSQL))
          AND run_id IN (SELECT id FROM agent_runs WHERE status IN (\(terminalStatuses)));
        """)
    }

    private var toolEventKindsSQL: String {
        [AgentEventKind.toolRequested, .toolApproved, .toolStarted, .toolFinished, .toolFailed]
            .map { quote($0.rawValue) }
            .joined(separator: ", ")
    }

    public func runs(sessionID: String, statuses: [AgentRunStatus]? = nil, limit: Int = 100) throws -> [AgentRun] {
        let statusPredicate: String
        if let statuses, !statuses.isEmpty {
            statusPredicate = " AND status IN (\(statuses.map { quote($0.rawValue) }.joined(separator: ", ")))"
        } else {
            statusPredicate = ""
        }
        return try query(sql: """
        SELECT id, session_id, group_id, status, started_at, completed_at, model, metadata_json
        FROM agent_runs WHERE session_id = \(quote(sessionID))\(statusPredicate)
        ORDER BY started_at DESC LIMIT \(limit)
        """).map(decodeAgentRun)
    }

    public func recentEvents(sessionID: String, limit: Int? = 100) throws -> [PersistedAgentEvent] {
        let limitClause = limit.map { " LIMIT \($0)" } ?? ""
        return try query(sql: """
        SELECT id, run_id, session_id, sequence, kind, payload_json, created_at
        FROM agent_events WHERE session_id = \(quote(sessionID)) AND kind != \(quote(AgentEventKind.sessionStatusChanged.rawValue))
        ORDER BY created_at DESC\(limitClause)
        """).map(decodePersistedAgentEvent)
    }

    public func appendJournalEvent(runID: String, sessionID: String, kind: AgentEventKind, payload: SessionOSJournalPayload, sequence: Int? = nil, createdAt: Date = Date()) throws {
        try append(event: PersistedAgentEvent(
            runID: runID,
            sessionID: sessionID,
            kind: kind,
            payloadJSON: json(payload),
            sequence: sequence ?? nextAgentEventSequence(runID: runID),
            createdAt: createdAt
        ))
    }

    // MARK: - Agent Audit Events

    public func append(auditEvent: AgentAuditEvent) throws {
        try execute("""
        INSERT INTO agent_audit_events
        (id, run_id, session_id, event_type, actor, capability, tool_name, decision, payload_json, created_at)
        VALUES (\(quote(auditEvent.id)), \(quote(auditEvent.runID)), \(quote(auditEvent.sessionID)), \(quote(auditEvent.eventType.rawValue)), \(quote(auditEvent.actor)), \(quote(auditEvent.capability?.rawValue)), \(quote(auditEvent.toolName)), \(quote(auditEvent.decision.map { json($0) })), \(quote(auditEvent.payloadJSON)), \(quote(iso(auditEvent.createdAt))))
        """)
    }

    public func agentAuditEvents(runID: String, limit: Int = 100) throws -> [AgentAuditEvent] {
        try query(sql: """
        SELECT id, run_id, session_id, event_type, actor, capability, tool_name, decision, payload_json, created_at
        FROM agent_audit_events WHERE run_id = \(quote(runID)) ORDER BY created_at ASC LIMIT \(limit)
        """).map(decodeAuditEvent)
    }

    // MARK: - Agent Pending Approvals

    public func upsert(pendingApproval approval: AgentPendingApproval) throws {
        try execute("""
        INSERT OR REPLACE INTO agent_pending_approvals
        (id, request_id, run_id, session_id, capability, tool_name, payload_json, status, created_at, updated_at)
        VALUES (\(quote(approval.id)), \(quote(approval.requestID)), \(quote(approval.runID)), \(quote(approval.sessionID)), \(quote(approval.capability.rawValue)), \(quote(approval.toolName)), \(quote(approval.payloadJSON)), \(quote(approval.status.rawValue)), \(quote(iso(approval.createdAt))), \(quote(iso(approval.updatedAt))))
        """)
    }

    public func pendingApprovals(runID: String, limit: Int = 100) throws -> [AgentPendingApproval] {
        try query(sql: """
        SELECT id, request_id, run_id, session_id, capability, tool_name, payload_json, status, created_at, updated_at
        FROM agent_pending_approvals WHERE run_id = \(quote(runID)) ORDER BY created_at ASC LIMIT \(limit)
        """).map(decodePendingApproval)
    }

    public func pendingApprovals(status: AgentPendingApprovalStatus = .pending, limit: Int = 100) throws -> [AgentPendingApproval] {
        try query(sql: """
        SELECT id, request_id, run_id, session_id, capability, tool_name, payload_json, status, created_at, updated_at
        FROM agent_pending_approvals WHERE status = \(quote(status.rawValue)) ORDER BY created_at ASC LIMIT \(limit)
        """).map(decodePendingApproval)
    }

    public func pendingApprovalPage(
        status: AgentPendingApprovalStatus = .pending,
        afterCreatedAt: Date? = nil,
        afterID: String? = nil,
        limit: Int = 50
    ) throws -> [AgentPendingApproval] {
        let boundedLimit = min(max(limit, 1), 101)
        let cursorClause: String
        if let afterCreatedAt, let afterID {
            let createdAt = quote(iso(afterCreatedAt))
            cursorClause = " AND (created_at > \(createdAt) OR (created_at = \(createdAt) AND id > \(quote(afterID))))"
        } else {
            cursorClause = ""
        }
        return try query(sql: """
        SELECT id, request_id, run_id, session_id, capability, tool_name, payload_json, status, created_at, updated_at
        FROM agent_pending_approvals
        WHERE status = \(quote(status.rawValue))\(cursorClause)
        ORDER BY created_at ASC, id ASC
        LIMIT \(boundedLimit)
        """).map(decodePendingApproval)
    }

    public func pendingApproval(requestID: String) throws -> AgentPendingApproval? {
        try query(sql: """
        SELECT id, request_id, run_id, session_id, capability, tool_name, payload_json, status, created_at, updated_at
        FROM agent_pending_approvals WHERE request_id = \(quote(requestID)) LIMIT 1
        """).map(decodePendingApproval).first
    }

    @discardableResult
    public func resolvePendingApproval(
        requestID: String,
        status: AgentPendingApprovalStatus,
        reason: String,
        actor: String = "human-reviewer"
    ) throws -> AgentPendingApproval {
        try withDatabaseLock {
            guard status != .pending else {
                throw SQLiteGraphKernelStoreError.invalidPendingApprovalResolution("resolution status must not remain pending")
            }
            guard var approval = try pendingApproval(requestID: requestID) else {
                throw SQLiteGraphKernelStoreError.pendingApprovalNotFound(requestID)
            }

            let now = Date()
            approval.status = status
            approval.updatedAt = now
            let outcome = permissionOutcome(forResolvedStatus: status)
            let decision = AgentPermissionDecision(
                requestID: approval.requestID,
                runID: approval.runID,
                sessionID: approval.sessionID,
                capability: approval.capability,
                outcome: outcome,
                reason: reason
            )
            let auditPayload = [
                "request_id": approval.requestID,
                "status": status.rawValue,
                "reason": reason
            ]

            try execute("BEGIN TRANSACTION;")
            do {
                try upsert(pendingApproval: approval)
                try append(auditEvent: AgentAuditEvent(
                    runID: approval.runID,
                    sessionID: approval.sessionID,
                    eventType: .permissionDecision,
                    actor: actor,
                    capability: approval.capability,
                    toolName: approval.toolName,
                    decision: decision,
                    payloadJSON: json(auditPayload),
                    createdAt: now
                ))
                try append(event: PersistedAgentEvent(
                    runID: approval.runID,
                    sessionID: approval.sessionID,
                    kind: .permissionResolved,
                    payloadJSON: json(decision),
                    sequence: try nextAgentEventSequence(runID: approval.runID),
                    createdAt: now
                ))
                try execute("COMMIT;")
            } catch {
                try? execute("ROLLBACK;")
                throw error
            }
            return approval
        }
    }

    // MARK: - Session OS Pending Plans & Branches

    public func upsert(pendingPlan plan: SessionPendingPlan) throws {
        try execute("""
        INSERT OR REPLACE INTO session_pending_plans
        (id, session_id, title, markdown_path, content_reference, status, created_at, updated_at, resolved_at, resolution_reason)
        VALUES (\(quote(plan.id)), \(quote(plan.sessionID)), \(quote(plan.title)), \(quote(plan.markdownPath)), \(quote(plan.contentReference)), \(quote(plan.status.rawValue)), \(quote(iso(plan.createdAt))), \(quote(iso(plan.updatedAt))), \(quote(plan.resolvedAt.map(iso))), \(quote(plan.resolutionReason)))
        """)
    }

    public func pendingPlan(id: String) throws -> SessionPendingPlan? {
        try query(sql: """
        SELECT id, session_id, title, markdown_path, content_reference, status, created_at, updated_at, resolved_at, resolution_reason
        FROM session_pending_plans WHERE id = \(quote(id)) LIMIT 1
        """).map(decodePendingPlan).first
    }

    public func pendingPlans(sessionID: String, status: SessionPendingPlanStatus? = nil, limit: Int = 100) throws -> [SessionPendingPlan] {
        let predicate = status.map { " AND status = \(quote($0.rawValue))" } ?? ""
        return try query(sql: """
        SELECT id, session_id, title, markdown_path, content_reference, status, created_at, updated_at, resolved_at, resolution_reason
        FROM session_pending_plans WHERE session_id = \(quote(sessionID))\(predicate)
        ORDER BY updated_at DESC LIMIT \(limit)
        """).map(decodePendingPlan)
    }

    @discardableResult
    public func resolvePendingPlan(id: String, status: SessionPendingPlanStatus, reason: String? = nil, now: Date = Date()) throws -> SessionPendingPlan {
        guard status == .accepted || status == .rejected || status == .expired else {
            throw SQLiteGraphKernelStoreError.executeFailed("pending plan resolution must be accepted, rejected, or expired")
        }
        guard var plan = try pendingPlan(id: id) else {
            throw SQLiteGraphKernelStoreError.executeFailed("pendingPlanNotFound: \(id)")
        }
        plan.status = status
        plan.updatedAt = now
        plan.resolvedAt = now
        plan.resolutionReason = reason
        try upsert(pendingPlan: plan)
        return plan
    }

    public func upsert(branchRecord record: SessionBranchRecord) throws {
        try execute("""
        INSERT OR REPLACE INTO session_branch_records
        (id, source_session_id, target_session_id, branch_point_message_id, branch_point_event_id, reason, created_at)
        VALUES (\(quote(record.id)), \(quote(record.sourceSessionID)), \(quote(record.targetSessionID)), \(quote(record.branchPointMessageID)), \(quote(record.branchPointEventID)), \(quote(record.reason)), \(quote(iso(record.createdAt))))
        """)
    }

    public func branchRecords(sourceSessionID: String? = nil, targetSessionID: String? = nil, limit: Int = 100) throws -> [SessionBranchRecord] {
        var conditions: [String] = []
        if let sourceSessionID { conditions.append("source_session_id = \(quote(sourceSessionID))") }
        if let targetSessionID { conditions.append("target_session_id = \(quote(targetSessionID))") }
        let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        return try query(sql: """
        SELECT id, source_session_id, target_session_id, branch_point_message_id, branch_point_event_id, reason, created_at
        FROM session_branch_records \(whereClause) ORDER BY created_at DESC LIMIT \(limit)
        """).map(decodeBranchRecord)
    }

    private func permissionOutcome(forResolvedStatus status: AgentPendingApprovalStatus) -> AgentPermissionOutcome {
        switch status {
        case .approved: .approved
        case .denied, .cancelled: .denied
        case .pending: .needsApproval
        }
    }

    private func nextAgentEventSequence(runID: String) throws -> Int {
        let rows = try query(sql: "SELECT COALESCE(MAX(sequence), -1) + 1 FROM agent_events WHERE run_id = \(quote(runID)) AND kind != \(quote(AgentEventKind.sessionStatusChanged.rawValue))")
        return rows.first?.first.flatMap(Int.init) ?? 0
    }

    private func upsertEpisodeFTS(_ episode: GraphEpisodeV3) throws {
        try execute("DELETE FROM graph_episodes_fts WHERE episode_id = \(quote(episode.id));")
        try execute("""
        INSERT INTO graph_episodes_fts(episode_id, graph_id, source_type, title, content, source_description)
        VALUES (\(quote(episode.id)), \(quote(episode.graphID)), \(quote(episode.sourceType.rawValue)), \(quote(episode.title)), \(quote(episode.content)), \(quote(episode.sourceDescription)))
        """)
    }

    private func upsertEntityFTS(_ entity: GraphEntity) throws {
        try execute("DELETE FROM graph_entities_fts WHERE entity_id = \(quote(entity.id));")
        try execute("""
        INSERT INTO graph_entities_fts(entity_id, graph_id, entity_kind, name, aliases, summary)
        VALUES (\(quote(entity.id)), \(quote(entity.graphID)), \(quote(entity.entityKind.rawValue)), \(quote(entity.name)), \(quote(entity.aliases.joined(separator: " "))), \(quote(entity.summary)))
        """)
    }

    private func upsertStatementFTS(_ statement: GraphStatement) throws {
        let subjectName = (try? entity(id: statement.subjectEntityID)?.name) ?? ""
        let objectName = (try? entity(id: statement.objectEntityID)?.name) ?? ""
        try execute("DELETE FROM graph_statements_fts WHERE statement_id = \(quote(statement.id));")
        try execute("""
        INSERT INTO graph_statements_fts(statement_id, graph_id, predicate, edge_kind, statement_text, subject_name, object_name)
        VALUES (\(quote(statement.id)), \(quote(statement.graphID)), \(quote(statement.predicate.rawValue)), \(quote(statement.edgeKind.rawValue)), \(quote(statement.statementText)), \(quote(subjectName)), \(quote(objectName)))
        """)
    }

    public static func baseOntologySpecs() -> [(String, String, Int, String, GraphEntityKind)] {
        let general = ["person", "organization", "location", "event", "artifact", "software", "hardware", "concept", "data_structure", "process", "metric", "time_expression", "publication", "law_policy", "natural_object"].map { ($0, $0.replacingOccurrences(of: "_", with: " "), 0, "general", GraphEntityKind.classNode) }
        let personal = ["email", "message", "conversation_thread", "contact", "calendar_event", "reminder", "task", "commitment", "preference", "habit", "goal", "address", "home", "family_member", "bill", "subscription", "health_record", "device", "account", "credential_reference", "purchase", "travel_plan", "meal", "exercise"].map { ($0, $0.replacingOccurrences(of: "_", with: " "), 1, "personal-life", GraphEntityKind.classNode) }
        let knowledge = ["question", "answer", "decision", "sop", "runbook", "work_object", "project", "milestone", "issue", "repository", "code_module", "design_doc", "research_note", "source_document", "claim", "argument", "constraint", "risk", "requirement"].map { ($0, $0.replacingOccurrences(of: "_", with: " "), 2, "knowledge-project", GraphEntityKind.classNode) }
        return general + personal + knowledge
    }

    private func decodeAgentRun(_ row: [String]) throws -> AgentRun {
        AgentRun(
            id: row[0],
            sessionID: row[1],
            groupID: row[2],
            status: AgentRunStatus(rawValue: row[3]) ?? .pending,
            startedAt: try date(row[4]),
            completedAt: try optionalDate(row[5]),
            model: nilIfEmpty(row[6]),
            metadata: try decode([String: String].self, row[7])
        )
    }

    private func decodePersistedAgentEvent(_ row: [String]) throws -> PersistedAgentEvent {
        PersistedAgentEvent(
            id: row[0],
            runID: row[1],
            sessionID: row[2],
            kind: AgentEventKind(rawValue: row[4]) ?? .runStarted,
            payloadJSON: row[5],
            sequence: Int(row[3]),
            createdAt: try date(row[6])
        )
    }

    private func decodeAuditEvent(_ row: [String]) throws -> AgentAuditEvent {
        AgentAuditEvent(
            id: row[0],
            runID: row[1],
            sessionID: row[2],
            eventType: AgentAuditEventType(rawValue: row[3]) ?? .toolFailed,
            actor: row[4],
            capability: nilIfEmpty(row[5]).flatMap(AgentPermissionCapability.init(rawValue:)),
            toolName: nilIfEmpty(row[6]),
            decision: try nilIfEmpty(row[7]).map { try decode(AgentPermissionDecision.self, $0) },
            payloadJSON: row[8],
            createdAt: try date(row[9])
        )
    }

    private func decodePendingApproval(_ row: [String]) throws -> AgentPendingApproval {
        AgentPendingApproval(
            id: row[0],
            requestID: row[1],
            runID: row[2],
            sessionID: row[3],
            capability: AgentPermissionCapability(rawValue: row[4]) ?? .modelCall,
            toolName: nilIfEmpty(row[5]),
            payloadJSON: row[6],
            status: AgentPendingApprovalStatus(rawValue: row[7]) ?? .pending,
            createdAt: try date(row[8]),
            updatedAt: try date(row[9])
        )
    }

    private func decodePendingPlan(_ row: [String]) throws -> SessionPendingPlan {
        SessionPendingPlan(
            id: row[0],
            sessionID: row[1],
            title: row[2],
            markdownPath: nilIfEmpty(row[3]),
            contentReference: nilIfEmpty(row[4]),
            status: SessionPendingPlanStatus(rawValue: row[5]) ?? .waitingForApproval,
            createdAt: try date(row[6]),
            updatedAt: try date(row[7]),
            resolvedAt: try optionalDate(row[8]),
            resolutionReason: nilIfEmpty(row[9])
        )
    }

    private func decodeBranchRecord(_ row: [String]) throws -> SessionBranchRecord {
        SessionBranchRecord(
            id: row[0],
            sourceSessionID: row[1],
            targetSessionID: row[2],
            branchPointMessageID: nilIfEmpty(row[3]),
            branchPointEventID: nilIfEmpty(row[4]),
            reason: row[5],
            createdAt: try date(row[6])
        )
    }

    private func decodeEpisode(_ row: [String]) throws -> GraphEpisodeV3 {
        GraphEpisodeV3(
            id: row[0], graphID: row[1], sourceType: GraphEpisodeV3SourceType(rawValue: row[2]) ?? .manual, sourceID: nilIfEmpty(row[3]), title: row[4], content: row[5], sourceDescription: row[6], occurredAt: try date(row[7]), ingestedAt: try date(row[8]), sessionID: nilIfEmpty(row[9]), workObjectID: nilIfEmpty(row[10]), status: GraphEntityStatus(rawValue: row[11]) ?? .active, metadata: try decode([String: String].self, row[12])
        )
    }

    private func decodeEntity(_ row: [String]) throws -> GraphEntity {
        GraphEntity(
            id: row[0], graphID: row[1], name: row[2], stableKey: row[3], entityKind: GraphEntityKind(rawValue: row[4]) ?? .entity, scope: GraphScope(rawValue: row[5]) ?? .personal, canonicalClassID: nilIfEmpty(row[6]), aliases: try decode([String].self, row[7]), summary: row[8], confidence: Double(row[9]) ?? 0, status: GraphEntityStatus(rawValue: row[10]) ?? .active, createdAt: try date(row[11]), updatedAt: try date(row[12]), validFrom: try optionalDate(row[13]), validUntil: try optionalDate(row[14]), supersededByEntityID: nilIfEmpty(row[15]), metadata: try decode([String: String].self, row[16])
        )
    }

    private func decodeStatement(_ row: [String]) throws -> GraphStatement {
        GraphStatement(
            id: row[0], graphID: row[1], subjectEntityID: row[2], predicate: GraphPredicate(rawValue: row[3]) ?? .relatedTo, objectEntityID: row[4], statementText: row[5], edgeKind: GraphEdgeKind(rawValue: row[6]) ?? .structural, validAt: try date(row[7]), invalidAt: try optionalDate(row[8]), committedAt: try date(row[9]), referenceTime: try optionalDate(row[10]), confidence: Double(row[11]) ?? 0, beliefStatus: GraphBeliefStatus(rawValue: row[12]) ?? .active, justifications: try decode([GraphJustification].self, row[13]), sourceEpisodeIDs: try decode([String].self, row[14]), invalidatedByStatementID: nilIfEmpty(row[15]), supersedesStatementIDs: try decode([String].self, row[16]), metadata: try decode([String: String].self, row[17])
        )
    }

    private func decodeOntologyClass(_ row: [String]) throws -> GraphOntologyClass {
        GraphOntologyClass(
            id: row[0], graphID: row[1], classEntityID: row[2], classID: row[3], displayName: row[4], layer: Int(row[5]) ?? 0, domain: row[6], lifecycleStatus: GraphOntologyClassLifecycleStatus(rawValue: row[7]) ?? .curated, description: row[8], createdAt: try date(row[9]), updatedAt: try date(row[10]), metadata: try decode([String: String].self, row[11])
        )
    }

    private func decodeAnomaly(_ row: [String]) throws -> GraphAnomaly {
        GraphAnomaly(
            id: row[0], graphID: row[1], anomalyType: GraphAnomalyType(rawValue: row[2]) ?? .commonSenseViolation, statementID: row[3], relatedStatementIDs: try decode([String].self, row[4]), severity: GraphAnomalySeverity(rawValue: row[5]) ?? .medium, status: GraphAnomalyStatus(rawValue: row[6]) ?? .open, detectedAt: try date(row[7]), resolvedAt: try optionalDate(row[8]), resolution: try decode([String: String].self, row[9]), metadata: try decode([String: String].self, row[10])
        )
    }

    private func decodeJob(_ row: [String]) throws -> GraphJobV3 {
        GraphJobV3(
            id: row[0], graphID: row[1], type: GraphJobV3Type(rawValue: row[2]) ?? .indexRefresh, status: GraphJobV3Status(rawValue: row[3]) ?? .queued, priority: Int(row[4]) ?? 0, payload: try decode([String: String].self, row[5]), attemptCount: Int(row[6]) ?? 0, maxAttempts: Int(row[7]) ?? 3, createdAt: try date(row[8]), updatedAt: try date(row[9]), nextRunAt: try date(row[10]), startedAt: try optionalDate(row[11]), finishedAt: try optionalDate(row[12]), errorCode: nilIfEmpty(row[13]), errorMessage: nilIfEmpty(row[14]), metadata: try decode([String: String].self, row[15])
        )
    }

    private func withDatabaseLock<T>(_ operation: () throws -> T) rethrows -> T {
        databaseLock.lock()
        defer { databaseLock.unlock() }
        return try operation()
    }

    private func execute(_ sql: String) throws {
        try withDatabaseLock {
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                throw SQLiteGraphKernelStoreError.executeFailed(Self.message(db))
            }
        }
    }

    private func query(sql: String) throws -> [[String]] {
        try withDatabaseLock {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteGraphKernelStoreError.prepareFailed(Self.message(db))
            }
            defer { sqlite3_finalize(statement) }
            var rows: [[String]] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_ROW {
                    let count = sqlite3_column_count(statement)
                    var row: [String] = []
                    for index in 0..<count {
                        if let cString = sqlite3_column_text(statement, index) {
                            row.append(String(cString: cString))
                        } else {
                            row.append("")
                        }
                    }
                    rows.append(row)
                } else if result == SQLITE_DONE {
                    break
                } else {
                    throw SQLiteGraphKernelStoreError.stepFailed(Self.message(db))
                }
            }
            return rows
        }
    }

    private func queryStrings(sql: String) throws -> [String] {
        try query(sql: sql).compactMap { $0.first }
    }

    private func columnNames(table: String) throws -> Set<String> {
        Set(try query(sql: "PRAGMA table_info(\(table));").compactMap { row in row[safe: 1] })
    }

    private func addColumnIfMissing(table: String, column: String, definition: String) throws {
        let columns = try columnNames(table: table)
        guard !columns.contains(column) else { return }
        try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
    }

    private func json<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value), let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: String) throws -> T {
        guard let data = value.data(using: .utf8) else { throw SQLiteGraphKernelStoreError.decodeFailed("Invalid UTF-8") }
        do { return try decoder.decode(type, from: data) } catch { throw SQLiteGraphKernelStoreError.decodeFailed(String(describing: error)) }
    }

    private func iso(_ date: Date) -> String {
        iso8601FormatterLock.lock()
        defer { iso8601FormatterLock.unlock() }
        return iso8601Formatter.string(from: date)
    }

    private func date(_ string: String) throws -> Date {
        iso8601FormatterLock.lock()
        defer { iso8601FormatterLock.unlock() }
        guard let date = iso8601Formatter.date(from: string) else { throw SQLiteGraphKernelStoreError.decodeFailed("Invalid date: \(string)") }
        return date
    }

    private func optionalDate(_ string: String) throws -> Date? {
        guard !string.isEmpty else { return nil }
        return try date(string)
    }

    private func nilIfEmpty(_ value: String) -> String? { value.isEmpty ? nil : value }

    private func quote(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private static func message(_ db: OpaquePointer?) -> String {
        guard let db, let message = sqlite3_errmsg(db) else { return "Unknown SQLite error" }
        return String(cString: message)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

public extension SQLiteGraphKernelStore {
    struct SessionSyncSnapshot: Sendable {
        public let storeID: String
        public let revision: Int64
        public let changedIDs: [String]
    }

    /// Only IDs and revisions are scanned; transcript bodies are loaded on demand.
    func sessionSyncSnapshot(storeID: String?, after revision: Int64?) throws -> SessionSyncSnapshot {
        try withDatabaseLock {
            if !sessionSyncTrackingInstalled {
                try execute("""
                CREATE TABLE IF NOT EXISTS session_sync_clock(singleton INTEGER PRIMARY KEY,store_id TEXT NOT NULL,revision INTEGER NOT NULL);
                INSERT OR IGNORE INTO session_sync_clock VALUES(1, '\(UUID().uuidString)', 0);
                CREATE TABLE IF NOT EXISTS session_sync_revisions(id TEXT PRIMARY KEY,revision INTEGER NOT NULL);
                CREATE INDEX IF NOT EXISTS idx_session_sync_revision ON session_sync_revisions(revision);
                """)
                for operation in ["INSERT", "UPDATE OF title,messages_json,updated_at,kind,labels_json,is_archived,deleted_at"] {
                    let suffix = operation.hasPrefix("UPDATE") ? "update" : "insert"
                    try execute("""
                    CREATE TRIGGER IF NOT EXISTS agent_sessions_sync_\(suffix) AFTER \(operation) ON agent_sessions BEGIN
                        UPDATE session_sync_clock SET revision=revision+1 WHERE singleton=1;
                        INSERT INTO session_sync_revisions VALUES(NEW.id,(SELECT revision FROM session_sync_clock WHERE singleton=1))
                        ON CONFLICT(id) DO UPDATE SET revision=excluded.revision;
                    END;
                    """)
                }
                sessionSyncTrackingInstalled = true
            }
            let clock = try query(sql: "SELECT store_id,revision FROM session_sync_clock WHERE singleton=1;")[0]
            let current = Int64(clock[1]) ?? 0
            let ids: [String]
            if storeID == clock[0], let revision, revision <= current {
                ids = try query(sql: "SELECT id FROM session_sync_revisions WHERE revision>\(revision) ORDER BY revision DESC;").map { $0[0] }
            } else {
                ids = try query(sql: "SELECT id FROM agent_sessions WHERE deleted_at IS NULL ORDER BY updated_at DESC;").map { $0[0] }
            }
            return SessionSyncSnapshot(storeID: clock[0], revision: current, changedIDs: ids)
        }
    }
}
