import Foundation
import SQLite3
import ConnorGraphCore

public enum SQLiteMemoryOSStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    case openFailed(String)
    case executeFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case decodeFailed(String)
    case missingRecord(String)

    public var description: String {
        switch self {
        case .openFailed(let message): "openFailed: \(message)"
        case .executeFailed(let message): "executeFailed: \(message)"
        case .prepareFailed(let message): "prepareFailed: \(message)"
        case .stepFailed(let message): "stepFailed: \(message)"
        case .decodeFailed(let message): "decodeFailed: \(message)"
        case .missingRecord(let message): "missingRecord: \(message)"
        }
    }
}

public final class SQLiteMemoryOSStore: @unchecked Sendable {
    public static let currentSchemaVersion = 11

    public static let requiredSchemaTables: Set<String> = [
        "memory_schema_migrations", "memory_legacy_import_runs", "memory_store_health_checks", "memory_builtin_datasets",
        "memory_account_sync_clock", "memory_account_sync_revisions",
        "memory_audit_events", "memory_processing_metrics", "memory_error_events", "memory_recovery_actions",
        "memory_discard_events", "memory_search_index_queue",
        "memory_l0_provenance_objects", "memory_l0_provenance_spans", "memory_l0_derivations", "memory_l0_content_hashes",
        "memory_l1_capture_events", "memory_l1_time_blocks", "memory_l1_time_block_events", "memory_l1_processing_queue", "memory_l1_queue_attempts", "memory_l1_dead_letter_queue",
        "memory_background_runs", "memory_background_messages", "memory_background_tool_calls",
        "memory_l2_nodes", "memory_l2_edges", "memory_l2_statements", "memory_l2_episodes", "memory_l2_processing_runs", "memory_l2_processing_artifacts", "memory_l2_projections", "memory_l2_projection_items",
        "memory_l3_beliefs", "memory_l3_belief_evidence", "memory_l3_belief_relations", "memory_l3_promotion_records",
        "memory_l4_entities", "memory_l4_entity_aliases", "memory_l4_entity_statements", "memory_l4_entity_statement_evidence", "memory_l4_archive_runs", "memory_l4_archive_statement_links", "memory_l4_merge_events", "memory_l4_split_events",
        "memory_l0_provenance_fts", "memory_l1_retrieval_fts", "memory_l2_nodes_fts", "memory_l2_statements_fts", "memory_l3_beliefs_fts", "memory_l4_entities_fts", "memory_l4_statements_fts"
    ]

    public static let requiredSchemaIndexes: Set<String> = [
        "idx_memory_account_sync_revision",
        "idx_memory_l0_provenance_source", "idx_memory_l0_provenance_time", "idx_memory_l0_spans_object",
        "idx_memory_l1_capture_state", "idx_memory_l1_event_type_id", "idx_memory_l1_time_blocks_status", "idx_memory_l1_queue_runnable", "idx_memory_l1_queue_idempotency",
        "idx_memory_background_runs_queue", "idx_memory_background_messages_run", "idx_memory_background_tool_calls_run",
        "idx_memory_l2_nodes_key", "idx_memory_l2_statements_subject", "idx_memory_l2_statements_temporal",
        "idx_memory_l3_beliefs_domain", "idx_memory_l3_beliefs_updated_at", "idx_memory_l3_belief_evidence_belief",
        "idx_memory_l4_entities_key", "idx_memory_l4_aliases_entity", "idx_memory_l4_statements_entity", "idx_memory_l4_statement_evidence_statement",
        "idx_memory_audit_events_time", "idx_memory_error_events_time", "idx_memory_search_index_queue_pending"
    ]

    public let databasePath: String
    /// L2/L3/L4 数据变更钩子（账号同步触发用；由 App 层注入，避免 Store 依赖 AppSupport）。
    public var onChange: (@Sendable () -> Void)?
    private var db: OpaquePointer?
    private let databaseLock = NSLock()
    // Formatting is also used outside the database lock; keep its lock independent.
    private let dateFormatterLock = NSLock()
    private let dateFormatter = ISO8601DateFormatter()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(path: String) throws {
        self.databasePath = path
        encoder.outputFormatting = [.sortedKeys]
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            throw SQLiteMemoryOSStoreError.openFailed(Self.message(db))
        }
        try configurePragmas()
    }

    deinit {
        databaseLock.lock()
        sqlite3_close(db)
        db = nil
        databaseLock.unlock()
    }

    public struct AccountSyncSnapshot: Sendable {
        public let storeID: String
        public let revision: Int64
        public let changedIDs: [String: [String]]
        public let liveKeys: Set<String>
        public func selecting(_ ids: [String: [String]]) -> AccountSyncSnapshot {
            AccountSyncSnapshot(storeID: storeID, revision: revision, changedIDs: ids, liveKeys: liveKeys)
        }
    }

    private static let accountSyncTables: [(String, String)] = [
        ("memory_l0", "memory_l0_provenance_objects"),
        ("memory_l0_spans", "memory_l0_provenance_spans"),
        ("memory_l1", "memory_l1_capture_events"),
        ("memory_l2", "memory_l2_statements"),
        ("memory_l2_nodes", "memory_l2_nodes"),
        ("memory_l3", "memory_l3_beliefs"),
        ("memory_l4_entities", "memory_l4_entities"),
        ("memory_l4_relations", "memory_l4_entity_statements")
    ]

    private func installAccountSyncTracking() throws {
        // Triggers cover raw SQL, remote imports and writes from other connections.
        // Keep only the latest revision per record, rather than an unbounded log.
        try execute("""
        CREATE TABLE IF NOT EXISTS memory_account_sync_clock (
            singleton INTEGER PRIMARY KEY CHECK(singleton = 1), store_id TEXT NOT NULL, revision INTEGER NOT NULL
        );
        INSERT OR IGNORE INTO memory_account_sync_clock VALUES (1, \(quote(UUID().uuidString)), 0);
        CREATE TABLE IF NOT EXISTS memory_account_sync_revisions (
            collection TEXT NOT NULL, record_id TEXT NOT NULL, revision INTEGER NOT NULL,
            PRIMARY KEY(collection, record_id)
        );
        CREATE INDEX IF NOT EXISTS idx_memory_account_sync_revision ON memory_account_sync_revisions(revision);
        """)
        for (collection, table) in Self.accountSyncTables {
            for (operation, row) in [("INSERT", "NEW"), ("UPDATE", "NEW"), ("DELETE", "OLD")] {
                try execute("""
                CREATE TRIGGER IF NOT EXISTS \(table)_account_sync_\(operation.lowercased())
                AFTER \(operation) ON \(table) BEGIN
                    UPDATE memory_account_sync_clock SET revision = revision + 1 WHERE singleton = 1;
                    INSERT INTO memory_account_sync_revisions(collection, record_id, revision)
                    VALUES ('\(collection)', \(row).id, (SELECT revision FROM memory_account_sync_clock WHERE singleton = 1))
                    ON CONFLICT(collection, record_id) DO UPDATE SET revision = excluded.revision;
                END;
                """)
            }
        }
    }

    public func accountSyncSnapshot(storeID: String?, after revision: Int64?) throws -> AccountSyncSnapshot {
        // A single SQLite read transaction makes the watermark and live IDs agree
        // even when another connection commits during the scan.
        try withDatabaseLock {
            try executeUnlocked("SAVEPOINT connor_account_sync_snapshot;")
            var released = false
            defer {
                if !released {
                    try? executeUnlocked("ROLLBACK TO connor_account_sync_snapshot;")
                    try? executeUnlocked("RELEASE connor_account_sync_snapshot;")
                }
            }
            let clock = try queryUnlocked(sql: "SELECT store_id, revision FROM memory_account_sync_clock WHERE singleton = 1;")
            guard let row = clock.first, let currentRevision = Int64(row[1]) else {
                throw SQLiteMemoryOSStoreError.missingRecord("account sync clock")
            }
            let incremental = storeID == row[0] && revision != nil && revision! <= currentRevision
            let changes = incremental ? try queryUnlocked(sql: "SELECT collection, record_id FROM memory_account_sync_revisions WHERE revision > \(revision!) ORDER BY revision DESC;") : []
            var changedIDs: [String: [String]] = [:]
            for change in changes { changedIDs[change[0], default: []].append(change[1]) }
            var liveKeys: Set<String> = []
            for (collection, table) in Self.accountSyncTables {
                let filter = collection == "memory_l1" ? " WHERE processing_state = 'pending'" : ""
                let ids = try queryUnlocked(sql: "SELECT id FROM \(table)\(filter);").map { $0[0] }
                for id in ids { liveKeys.insert("\(collection)|\(id)") }
                if !incremental { changedIDs[collection] = ids }
            }
            try executeUnlocked("RELEASE connor_account_sync_snapshot;")
            released = true
            return AccountSyncSnapshot(storeID: row[0], revision: currentRevision, changedIDs: changedIDs, liveKeys: liveKeys)
        }
    }

    private func accountSyncIDFilter(_ ids: [String]?) -> String {
        guard let ids else { return "" }
        guard !ids.isEmpty else { return "WHERE 0" }
        return "WHERE id IN (\(ids.map(quote).joined(separator: ",")))"
    }

    public func configurePragmas() throws {
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = NORMAL;")
        try execute("PRAGMA busy_timeout = 5000;")
        try execute("PRAGMA temp_store = MEMORY;")
        // Performance optimizations
        try execute("PRAGMA cache_size = -40000;")  // 40MB cache (negative = KB)
        try execute("PRAGMA mmap_size = 268435456;")  // 256MB memory-mapped I/O
        try execute("PRAGMA page_size = 4096;")
    }

    public func migrate() throws {
        try configurePragmas()
        try rebuildLegacyL3BeliefSchemaIfNeeded()
        try execute(Self.schemaSQL)
        try execute("CREATE INDEX IF NOT EXISTS idx_memory_l1_event_type_id ON memory_l1_capture_events(event_type, id);")
        try installAccountSyncTracking()
        try execute("DROP TABLE IF EXISTS memory_profile_compaction_snapshots;")
        try addL1IntentNormalizationColumnsIfNeeded()
        try execute("PRAGMA user_version = \(Self.currentSchemaVersion);")
        try execute("""
        INSERT OR REPLACE INTO memory_schema_migrations(version, name, applied_at, metadata_json)
        VALUES (\(Self.currentSchemaVersion), 'indexed_recent_context', \(quote(iso(Date()))), '{}')
        """)
        // Optimize indexes after migration
        try execute("PRAGMA optimize;")
    }

    public func schemaUserVersion() throws -> Int {
        Int(try query(sql: "PRAGMA user_version;").first?.first ?? "0") ?? 0
    }

    public func tableNames() throws -> Set<String> {
        Set(try queryStrings(sql: "SELECT name FROM sqlite_master WHERE type IN ('table', 'view')"))
    }

    private func rebuildLegacyL3BeliefSchemaIfNeeded() throws {
        let tables = try tableNames()
        guard tables.contains("memory_l3_beliefs") else { return }
        let columns = try query(sql: "PRAGMA table_info(memory_l3_beliefs);").map { $0[1] }
        guard columns.contains("topic") || columns.contains("projection_kind") || columns.contains("metadata_json") else { return }
        try execute("DROP TABLE IF EXISTS memory_l3_beliefs_fts;")
        try execute("DROP TABLE IF EXISTS memory_l3_beliefs;")
    }

    private func addL1IntentNormalizationColumnsIfNeeded() throws {
        let columns = Set(try query(sql: "PRAGMA table_info(memory_l1_capture_events);").map { $0[1] })
        if !columns.contains("retrieval_text") {
            try execute("ALTER TABLE memory_l1_capture_events ADD COLUMN retrieval_text TEXT;")
        }
        if !columns.contains("normalization_status") {
            try execute("ALTER TABLE memory_l1_capture_events ADD COLUMN normalization_status TEXT NOT NULL DEFAULT 'not_required';")
        }
    }

    public func indexNames() throws -> Set<String> {
        Set(try queryStrings(sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
    }

    public func schemaHealthReport(now: Date = Date()) throws -> MemoryOSStoreHealthReport {
        let actualVersion = try schemaUserVersion()
        let tables = try tableNames()
        let indexes = try indexNames()
        let missingTables = Self.requiredSchemaTables.subtracting(tables).sorted()
        let missingIndexes = Self.requiredSchemaIndexes.subtracting(indexes).sorted()
        let status: MemoryOSHealthStatus
        if actualVersion < Self.currentSchemaVersion {
            status = .migrationRequired
        } else if missingTables.isEmpty && missingIndexes.isEmpty {
            status = .healthy
        } else {
            status = .warning
        }
        return MemoryOSStoreHealthReport(expectedVersion: Self.currentSchemaVersion, actualVersion: actualVersion, status: status, missingTables: missingTables, missingIndexes: missingIndexes, checkedAt: now)
    }

    public func pragmaValue(_ name: String) throws -> String? {
        try query(sql: "PRAGMA \(name);").first?.first
    }

    // MARK: - Built-in datasets

    public func saveBuiltinDataset(id: String, kind: String, version: String, installedAt: Date = Date(), manifest: [String: String] = [:], stats: [String: String] = [:]) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_builtin_datasets
        (id, kind, version, installed_at, manifest_json, stats_json)
        VALUES (\(quote(id)), \(quote(kind)), \(quote(version)), \(quote(iso(installedAt))), \(quote(json(manifest))), \(quote(json(stats))))
        """)
    }

    public func builtinDataset(id: String) throws -> [String: String]? {
        guard let row = try query(sql: """
        SELECT id, kind, version, installed_at, manifest_json, stats_json
        FROM memory_builtin_datasets WHERE id = \(quote(id)) LIMIT 1
        """).first else { return nil }
        var result: [String: String] = [
            "id": row[0],
            "kind": row[1],
            "version": row[2],
            "installed_at": row[3]
        ]
        let manifest = try decode([String: String].self, row[4])
        let stats = try decode([String: String].self, row[5])
        for (key, value) in manifest { result["manifest.\(key)"] = value }
        for (key, value) in stats { result["stats.\(key)"] = value }
        return result
    }

    // MARK: - Search index queue

    public func enqueueSearchIndexChange(layer: String, recordID: String, operation: String = "upsert", now: Date = Date()) throws {
        let id = "\(layer):\(recordID):\(operation)"
        try execute("""
        INSERT OR REPLACE INTO memory_search_index_queue
        (id, layer, record_id, operation, created_at, processed_at, status, error)
        VALUES (\(quote(id)), \(quote(layer)), \(quote(recordID)), \(quote(operation)), \(quote(iso(now))), NULL, 'pending', NULL)
        """)
    }

    public func pendingSearchIndexQueueItems(limit: Int = 100) throws -> [[String: String]] {
        let columns = ["id", "layer", "record_id", "operation", "created_at", "processed_at", "status", "error"]
        return try query(sql: """
        SELECT id, layer, record_id, operation, created_at, processed_at, status, error
        FROM memory_search_index_queue
        WHERE status = 'pending'
        ORDER BY created_at ASC
        LIMIT \(max(1, min(limit, 1_000)))
        """).map { row in
            Dictionary(uniqueKeysWithValues: zip(columns, row))
        }
    }

    public func markSearchIndexQueueItemProcessed(id: String, now: Date = Date()) throws {
        try execute("""
        UPDATE memory_search_index_queue
        SET status = 'processed', processed_at = \(quote(iso(now))), error = NULL
        WHERE id = \(quote(id))
        """)
    }

    public func markSearchIndexQueueItemFailed(id: String, error: String, now: Date = Date()) throws {
        try execute("""
        UPDATE memory_search_index_queue
        SET status = 'failed', processed_at = \(quote(iso(now))), error = \(quote(error))
        WHERE id = \(quote(id))
        """)
    }

    public func searchIndexQueuePendingCount() throws -> Int {
        Int(try query(sql: "SELECT COUNT(*) FROM memory_search_index_queue WHERE status = 'pending'").first?.first ?? "0") ?? 0
    }

    public func searchIndexQueueFailedCount() throws -> Int {
        Int(try query(sql: "SELECT COUNT(*) FROM memory_search_index_queue WHERE status = 'failed'").first?.first ?? "0") ?? 0
    }

    /// Marks every pending queue item processed. Used after a full index rebuild,
    /// where the rebuilt index already reflects the entire database, so the
    /// backlog no longer represents work to do.
    public func markAllSearchIndexQueueProcessed(now: Date = Date()) throws {
        try execute("""
        UPDATE memory_search_index_queue
        SET status = 'processed', processed_at = \(quote(iso(now))), error = NULL
        WHERE status = 'pending'
        """)
    }

    // MARK: - L0

    public func upsert(provenance object: MemoryOSProvenanceObject) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l0_provenance_objects
        (id, source_type, source_id, title, content, content_hash, occurred_at, ingested_at, session_id, work_object_id, confidentiality, status, metadata_json)
        VALUES (\(quote(object.id)), \(quote(object.sourceType.rawValue)), \(quote(object.sourceID)), \(quote(object.title)), \(quote(object.content)), \(quote(object.contentHash)), \(quote(iso(object.occurredAt))), \(quote(iso(object.ingestedAt))), \(quote(object.sessionID)), \(quote(object.workObjectID)), \(quote(object.confidentiality.rawValue)), \(quote(object.status.rawValue)), \(quote(json(object.metadata))))
        """)
        try execute("DELETE FROM memory_l0_provenance_fts WHERE object_id = \(quote(object.id));")
        try execute("""
        INSERT INTO memory_l0_provenance_fts(object_id, source_type, title, content)
        VALUES (\(quote(object.id)), \(quote(object.sourceType.rawValue)), \(quote(object.title)), \(quote(object.content)))
        """)
        try enqueueSearchIndexChange(layer: "L0", recordID: object.id)
    }

    public func provenanceObject(id: String) throws -> MemoryOSProvenanceObject? {
        try query(sql: """
        SELECT id, source_type, source_id, title, content, content_hash, occurred_at, ingested_at, session_id, work_object_id, confidentiality, status, metadata_json
        FROM memory_l0_provenance_objects WHERE id = \(quote(id)) LIMIT 1
        """).map(decodeProvenanceObject).first
    }

    public func listAllProvenanceObjects(ids: [String]? = nil) throws -> [MemoryOSProvenanceObject] {
        try query(sql: """
        SELECT id, source_type, source_id, title, content, content_hash, occurred_at, ingested_at, session_id, work_object_id, confidentiality, status, metadata_json
        FROM memory_l0_provenance_objects
        \(accountSyncIDFilter(ids))
        ORDER BY ingested_at ASC, id ASC
        """).map(decodeProvenanceObject)
    }

    public func deleteProvenanceObject(id: String) throws {
        try execute("DELETE FROM memory_l0_derivations WHERE source_span_id IN (SELECT id FROM memory_l0_provenance_spans WHERE provenance_object_id = \(quote(id)))")
        try execute("DELETE FROM memory_l0_provenance_spans WHERE provenance_object_id = \(quote(id));")
        try execute("DELETE FROM memory_l0_content_hashes WHERE provenance_object_id = \(quote(id));")
        try execute("DELETE FROM memory_l0_provenance_objects WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l0_provenance_fts WHERE object_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L0", recordID: id)
        onChange?()
    }

    public func upsert(span: MemoryOSProvenanceSpan) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l0_provenance_spans
        (id, provenance_object_id, start_offset, end_offset, text, metadata_json)
        VALUES (\(quote(span.id)), \(quote(span.provenanceObjectID)), \(quote(span.startOffset.map(String.init))), \(quote(span.endOffset.map(String.init))), \(quote(span.text)), \(quote(json(span.metadata))))
        """)
    }

    public func listAllProvenanceSpans(ids: [String]? = nil) throws -> [MemoryOSProvenanceSpan] {
        try query(sql: """
        SELECT id, provenance_object_id, start_offset, end_offset, text, metadata_json
        FROM memory_l0_provenance_spans
        \(accountSyncIDFilter(ids))
        ORDER BY id ASC
        """).map(decodeProvenanceSpan)
    }

    public func deleteSpan(id: String) throws {
        try execute("DELETE FROM memory_l0_provenance_spans WHERE id = \(quote(id));")
    }

    // MARK: - L1

    public func upsert(captureEvent event: MemoryOSCaptureEvent) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l1_capture_events
        (id, provenance_object_id, event_type, occurred_at, token_estimate, processing_state, retrieval_text, normalization_status, metadata_json)
        VALUES (\(quote(event.id)), \(quote(event.provenanceObjectID)), \(quote(event.eventType)), \(quote(iso(event.occurredAt))), \(event.tokenEstimate), \(quote(event.processingState.rawValue)), \(quote(event.retrievalText)), \(quote(event.normalizationStatus.rawValue)), \(quote(json(event.metadata))))
        """)
        try execute("DELETE FROM memory_l1_retrieval_fts WHERE capture_event_id = \(quote(event.id));")
        if let retrievalText = event.retrievalText, !retrievalText.isEmpty {
            try execute("""
            INSERT INTO memory_l1_retrieval_fts(capture_event_id, event_type, retrieval_text)
            VALUES (\(quote(event.id)), \(quote(event.eventType)), \(quote(retrievalText)))
            """)
        }
        try enqueueSearchIndexChange(layer: "L1", recordID: event.id)
    }

    public func listAllCaptureEvents(ids: [String]? = nil) throws -> [MemoryOSCaptureEvent] {
        try query(sql: """
        SELECT id, provenance_object_id, event_type, occurred_at, token_estimate, processing_state, retrieval_text, normalization_status, metadata_json
        FROM memory_l1_capture_events
        \(accountSyncIDFilter(ids))
        ORDER BY occurred_at ASC, id ASC
        """).map(decodeCaptureEvent)
    }

    public func captureEvents(ids: [String]) throws -> [MemoryOSCaptureEvent] {
        guard !ids.isEmpty else { return [] }
        let quoted = ids.map(quote).joined(separator: ",")
        let rows = try query(sql: """
        SELECT id, provenance_object_id, event_type, occurred_at, token_estimate, processing_state, retrieval_text, normalization_status, metadata_json
        FROM memory_l1_capture_events
        WHERE id IN (\(quoted))
        """).map(decodeCaptureEvent)
        let order = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        return rows.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
    }

    public func deleteCaptureEvent(id: String) throws {
        try execute("DELETE FROM memory_l1_capture_events WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l1_retrieval_fts WHERE capture_event_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L1", recordID: id)
        onChange?()
    }

    public func upsert(timeBlock block: MemoryOSTimeBlock) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l1_time_blocks
        (id, title, started_at, ended_at, token_estimate, status, metadata_json)
        VALUES (\(quote(block.id)), \(quote(block.title)), \(quote(iso(block.startedAt))), \(quote(iso(block.endedAt))), \(block.tokenEstimate), \(quote(block.status.rawValue)), \(quote(json(block.metadata))))
        """)
    }

    public func enqueue(_ item: MemoryOSQueueItem) throws {
        try execute("""
        INSERT INTO memory_l1_processing_queue
        (id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message)
        VALUES (\(quote(item.id)), \(quote(item.kind)), \(quote(item.status.rawValue)), \(item.priority), \(quote(item.payloadJSON)), \(item.attemptCount), \(item.maxAttempts), \(quote(iso(item.nextRunAt))), \(quote(item.lockedAt.map(iso))), \(quote(item.lockedBy)), \(quote(item.leaseExpiresAt.map(iso))), \(quote(item.idempotencyKey)), \(quote(item.payloadHash)), \(quote(iso(item.createdAt))), \(quote(iso(item.updatedAt))), \(quote(item.errorCode)), \(quote(item.errorMessage)))
        ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            status = excluded.status,
            priority = excluded.priority,
            payload_json = excluded.payload_json,
            attempt_count = excluded.attempt_count,
            max_attempts = excluded.max_attempts,
            next_run_at = excluded.next_run_at,
            locked_at = excluded.locked_at,
            locked_by = excluded.locked_by,
            lease_expires_at = excluded.lease_expires_at,
            idempotency_key = excluded.idempotency_key,
            payload_hash = excluded.payload_hash,
            updated_at = excluded.updated_at,
            error_code = excluded.error_code,
            error_message = excluded.error_message
        """)
    }

    public func enqueueIfAbsent(_ item: MemoryOSQueueItem) throws -> MemoryOSQueueEnqueueResult {
        if let existing = try queueItem(idempotencyKey: item.idempotencyKey) {
            return .existing(existing)
        }
        if let existing = try queueItem(id: item.id) {
            return .existing(existing)
        }
        try enqueue(item)
        guard let inserted = try queueItem(id: item.id) else {
            throw SQLiteMemoryOSStoreError.executeFailed("Inserted queue item could not be loaded: \(item.id)")
        }
        return .inserted(inserted)
    }

    public func saveQueueAttempt(queueItemID: String, attemptNumber: Int, status: MemoryOSQueueStatus, startedAt: Date, finishedAt: Date? = nil, errorCode: String? = nil, errorMessage: String? = nil, metadata: [String: String] = [:]) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l1_queue_attempts
        (id, queue_item_id, attempt_number, status, started_at, finished_at, error_code, error_message, metadata_json)
        VALUES (\(quote("\(queueItemID):attempt:\(attemptNumber)")), \(quote(queueItemID)), \(attemptNumber), \(quote(status.rawValue)), \(quote(iso(startedAt))), \(quote(finishedAt.map(iso))), \(quote(errorCode)), \(quote(errorMessage)), \(quote(json(metadata))))
        """)
    }

    public func saveDeadLetter(queueItem item: MemoryOSQueueItem, now: Date = Date(), metadata: [String: String] = [:]) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l1_dead_letter_queue
        (id, queue_item_id, failed_payload_json, error_code, error_message, created_at, metadata_json)
        VALUES (\(quote("dead:\(item.id)")), \(quote(item.id)), \(quote(item.payloadJSON)), \(quote(item.errorCode ?? "unknown_error")), \(quote(item.errorMessage ?? "Unknown Memory OS processing error")), \(quote(iso(now))), \(quote(json(metadata))))
        """)
    }

    public func queueItem(id: String) throws -> MemoryOSQueueItem? {
        try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue WHERE id = \(quote(id)) LIMIT 1
        """).map(decodeQueueItem).first
    }

    public func queueItem(idempotencyKey: String) throws -> MemoryOSQueueItem? {
        try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue WHERE idempotency_key = \(quote(idempotencyKey)) LIMIT 1
        """).map(decodeQueueItem).first
    }

    public func runnableQueueItems(kind: String? = nil, limit: Int = 10, now: Date = Date()) throws -> [MemoryOSQueueItem] {
        let kindClause = kind.map { " AND kind = \(quote($0))" } ?? ""
        return try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue
        WHERE status IN ('pending', 'retry_scheduled') AND next_run_at <= \(quote(iso(now)))\(kindClause)
        ORDER BY priority DESC, next_run_at ASC
        LIMIT \(limit)
        """).map(decodeQueueItem)
    }

    public func expiredLeaseQueueItems(limit: Int = 100, now: Date = Date()) throws -> [MemoryOSQueueItem] {
        try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue
        WHERE status IN ('leased', 'processing')
          AND lease_expires_at IS NOT NULL
          AND lease_expires_at < \(quote(iso(now)))
        ORDER BY lease_expires_at ASC
        LIMIT \(limit)
        """).map(decodeQueueItem)
    }

    public func deadLetterQueueItems(kinds: [String], limit: Int = 100) throws -> [MemoryOSQueueItem] {
        guard !kinds.isEmpty else { return [] }
        let kindList = kinds.map(quote).joined(separator: ", ")
        return try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue
        WHERE status = 'dead_letter' AND kind IN (\(kindList))
        ORDER BY updated_at ASC
        LIMIT \(limit)
        """).map(decodeQueueItem)
    }

    public func deleteDeadLetter(queueItemID: String) throws {
        try execute("DELETE FROM memory_l1_dead_letter_queue WHERE queue_item_id = \(quote(queueItemID));")
    }

    public func leaseQueueItem(id: String, workerID: String, now: Date = Date(), leaseDuration: TimeInterval = 300) throws -> MemoryOSQueueItem? {
        guard var item = try queueItem(id: id) else { return nil }
        guard [.pending, .retryScheduled].contains(item.status), item.nextRunAt <= now else { return nil }
        item.status = .processing
        item.lockedAt = now
        item.lockedBy = workerID
        item.leaseExpiresAt = now.addingTimeInterval(leaseDuration)
        item.updatedAt = now
        try enqueue(item)
        return item
    }

    public func queueItems(kinds: [String] = [], statuses: [MemoryOSQueueStatus] = [], errorCodes: [String] = [], limit: Int = 1_000) throws -> [MemoryOSQueueItem] {
        var conditions: [String] = []
        if !kinds.isEmpty {
            conditions.append("kind IN (\(kinds.map(quote).joined(separator: ",")))")
        }
        if !statuses.isEmpty {
            conditions.append("status IN (\(statuses.map { quote($0.rawValue) }.joined(separator: ",")))")
        }
        if !errorCodes.isEmpty {
            conditions.append("error_code IN (\(errorCodes.map(quote).joined(separator: ",")))")
        }
        let whereClause = conditions.isEmpty ? "" : "WHERE \(conditions.joined(separator: " AND "))"
        return try query(sql: """
        SELECT id, kind, status, priority, payload_json, attempt_count, max_attempts, next_run_at, locked_at, locked_by, lease_expires_at, idempotency_key, payload_hash, created_at, updated_at, error_code, error_message
        FROM memory_l1_processing_queue
        \(whereClause)
        ORDER BY next_run_at ASC, id ASC
        LIMIT \(limit)
        """).map(decodeQueueItem)
    }

    // MARK: - L2

    public func upsert(node: MemoryOSNode) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l2_nodes
        (id, stable_key, node_type, name, summary, created_at, updated_at, metadata_json)
        VALUES (\(quote(node.id)), \(quote(node.stableKey)), \(quote(node.nodeType)), \(quote(node.name)), \(quote(node.summary)), \(quote(iso(node.createdAt))), \(quote(iso(node.updatedAt))), \(quote(json(node.metadata))))
        """)
        try execute("DELETE FROM memory_l2_nodes_fts WHERE node_id = \(quote(node.id));")
        try execute("INSERT INTO memory_l2_nodes_fts(node_id, node_type, name, summary) VALUES (\(quote(node.id)), \(quote(node.nodeType)), \(quote(node.name)), \(quote(node.summary)))")
        try enqueueSearchIndexChange(layer: "L2", recordID: node.id)
        
        // Invalidate L2 cache
        MemoryOSQueryCache.shared.invalidateL2()
        // Also invalidate profile cache if this is a current_user node
        if node.id.contains("current-user") || node.metadata["person_role"] == "current_user" {
            MemoryOSQueryCache.shared.invalidateProfile()
        }
        onChange?()
    }

    public func listAllNodes(ids: [String]? = nil) throws -> [MemoryOSNode] {
        try query(sql: """
        SELECT id, stable_key, node_type, name, summary, created_at, updated_at, metadata_json
        FROM memory_l2_nodes
        \(accountSyncIDFilter(ids))
        ORDER BY updated_at ASC, id ASC
        """).map(decodeNode)
    }

    public func deleteNode(id: String) throws {
        try execute("DELETE FROM memory_l2_nodes WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l2_nodes_fts WHERE node_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L2", recordID: id)
        MemoryOSQueryCache.shared.invalidateL2()
        MemoryOSQueryCache.shared.invalidateProfile()
        onChange?()
    }

    public func upsert(statement: MemoryOSStatement) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l2_statements
        (id, subject_id, predicate, object_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json)
        VALUES (\(quote(statement.id)), \(quote(statement.subjectID)), \(quote(statement.predicate)), \(quote(statement.objectID)), \(quote(statement.text)), \(quote(statement.assertionKind.rawValue)), \(statement.confidence), \(quote(iso(statement.validAt))), \(quote(iso(statement.committedAt))), \(quote(json(statement.evidenceSpanIDs))), \(quote(statement.sourceArtifactID)), \(quote(json(statement.metadata))))
        """)
        try execute("DELETE FROM memory_l2_statements_fts WHERE statement_id = \(quote(statement.id));")
        try execute("INSERT INTO memory_l2_statements_fts(statement_id, predicate, text) VALUES (\(quote(statement.id)), \(quote(statement.predicate)), \(quote(statement.text)))")
        try enqueueSearchIndexChange(layer: "L2", recordID: statement.id)
        
        // Invalidate L2 cache
        MemoryOSQueryCache.shared.invalidateL2()
        // Also invalidate profile cache if this is a current_user statement
        if statement.metadata["person_role"] == "current_user" || statement.subjectID.contains("current-user") {
            MemoryOSQueryCache.shared.invalidateProfile()
        }
        onChange?()
    }

    public func listAllStatements(ids: [String]? = nil) throws -> [MemoryOSStatement] {
        try query(sql: """
        SELECT id, subject_id, predicate, object_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json
        FROM memory_l2_statements
        \(accountSyncIDFilter(ids))
        ORDER BY committed_at ASC, id ASC
        """).map(decodeStatement)
    }

    public func deleteStatement(id: String) throws {
        try execute("DELETE FROM memory_l2_statements WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l2_statements_fts WHERE statement_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L2", recordID: id)
        MemoryOSQueryCache.shared.invalidateL2()
        MemoryOSQueryCache.shared.invalidateProfile()
        onChange?()
    }

    public func saveProjectionBatch(_ batch: MemoryOSProjectionBatch) throws {
        for node in batch.nodes { try upsert(node: node) }
        for statement in batch.statements { try upsert(statement: statement) }
        for entity in batch.entities { try upsert(entity: entity) }
        for entityStatement in batch.entityStatements { try upsert(entityStatement: entityStatement) }
        for belief in batch.beliefs { try upsert(belief: belief) }
        try execute("""
        INSERT OR REPLACE INTO memory_l2_projections(id, projection_key, title, content, refreshed_at, metadata_json)
        VALUES (\(quote("projection:\(batch.artifactID)")), \(quote("artifact:\(batch.artifactID)")), 'Artifact projection', \(quote(json(batch))), \(quote(iso(Date()))), \(quote(json([
            "artifact_id": batch.artifactID,
            "node_count": String(batch.nodes.count),
            "statement_count": String(batch.statements.count),
            "entity_count": String(batch.entities.count),
            "belief_count": String(batch.beliefs.count)
        ]))))
        """)
    }

    public func searchStatementsFTS(query: String, limit: Int = 20) throws -> [String] {
        let match = FTS5QuerySanitizer.sanitizeTerm(query)
        return try queryStrings(sql: "SELECT statement_id FROM memory_l2_statements_fts WHERE memory_l2_statements_fts MATCH \(quote(match)) LIMIT \(limit)")
    }

    // MARK: - L3

    public func upsert(belief: MemoryOSBelief) throws {
        let existingCreatedAt = try queryStrings(sql: "SELECT created_at FROM memory_l3_beliefs WHERE id = \(quote(belief.id)) LIMIT 1").first
        let createdAt = existingCreatedAt ?? iso(belief.createdAt)
        try execute("""
        INSERT OR REPLACE INTO memory_l3_beliefs
        (id, statement, domain, related_object_names, created_at, updated_at)
        VALUES (\(quote(belief.id)), \(quote(belief.statement)), \(quote(belief.domain)), \(quote(belief.relatedObjectNames)), \(quote(createdAt)), \(quote(iso(belief.updatedAt))))
        """)
        try execute("DELETE FROM memory_l3_beliefs_fts WHERE belief_id = \(quote(belief.id));")
        try execute("INSERT INTO memory_l3_beliefs_fts(belief_id, statement) VALUES (\(quote(belief.id)), \(quote(belief.statement)))")
        try enqueueSearchIndexChange(layer: "L3", recordID: belief.id)
        onChange?()
    }

    public func listAllBeliefs(ids: [String]? = nil) throws -> [MemoryOSBelief] {
        try query(sql: """
        SELECT id, statement, domain, related_object_names, created_at, updated_at
        FROM memory_l3_beliefs
        \(accountSyncIDFilter(ids))
        ORDER BY created_at ASC, id ASC
        """).map(decodeBelief)
    }

    public func deleteBelief(id: String) throws {
        try execute("DELETE FROM memory_l3_beliefs WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l3_beliefs_fts WHERE belief_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L3", recordID: id)
        onChange?()
    }

    public func listL3Domains() throws -> [MemoryOSL3DomainSummary] {
        try query(sql: """
        SELECT domain, COUNT(*) AS belief_count, MAX(updated_at) AS latest_updated_at
        FROM memory_l3_beliefs
        GROUP BY domain
        ORDER BY belief_count DESC, domain ASC
        """).map { row in
            MemoryOSL3DomainSummary(
                domain: row[safe: 0] ?? "general-knowledge",
                beliefCount: Int(row[safe: 1] ?? "0") ?? 0,
                latestUpdatedAt: try (row[safe: 2]).map(date)
            )
        }
    }

    // MARK: - L4

    public func upsert(entity: MemoryOSEntity) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l4_entities
        (id, stable_key, entity_type, name, aliases_json, summary, confidence, created_at, updated_at, valid_from, metadata_json)
        VALUES (\(quote(entity.id)), \(quote(entity.stableKey)), \(quote(entity.entityType)), \(quote(entity.name)), \(quote(json(entity.aliases))), \(quote(entity.summary)), \(entity.confidence), \(quote(iso(entity.createdAt))), \(quote(iso(entity.updatedAt))), \(quote(entity.validFrom.map(iso))), \(quote(json(entity.metadata))))
        """)
        for alias in entity.aliases {
            try execute("""
            INSERT OR REPLACE INTO memory_l4_entity_aliases(id, entity_id, alias, normalized_alias, created_at, metadata_json)
            VALUES (\(quote("\(entity.id):alias:\(alias)")), \(quote(entity.id)), \(quote(alias)), \(quote(alias.lowercased())), \(quote(iso(Date()))), '{}')
            """)
        }
        try execute("DELETE FROM memory_l4_entities_fts WHERE entity_id = \(quote(entity.id));")
        try execute("INSERT INTO memory_l4_entities_fts(entity_id, entity_type, name, aliases, summary) VALUES (\(quote(entity.id)), \(quote(entity.entityType)), \(quote(entity.name)), \(quote(entity.aliases.joined(separator: " "))), \(quote(entity.summary)))")
        try enqueueSearchIndexChange(layer: "L4", recordID: entity.id)
        
        // Invalidate L4 cache
        MemoryOSQueryCache.shared.invalidateL4()
        // Also invalidate profile cache if this is a current_user entity
        if entity.metadata["person_role"] == "current_user" || entity.metadata["stable_key"] == "current_user" {
            MemoryOSQueryCache.shared.invalidateProfile()
        }
        onChange?()
    }

    public func listAllEntities(ids: [String]? = nil) throws -> [MemoryOSEntity] {
        try query(sql: """
        SELECT id, stable_key, entity_type, name, aliases_json, summary, confidence, created_at, updated_at, valid_from, metadata_json
        FROM memory_l4_entities
        \(accountSyncIDFilter(ids))
        ORDER BY created_at ASC, id ASC
        """).map(decodeEntity)
    }

    public func deleteEntity(id: String) throws {
        try execute("DELETE FROM memory_l4_entities WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l4_entity_aliases WHERE entity_id = \(quote(id));")
        try execute("DELETE FROM memory_l4_entities_fts WHERE entity_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L4", recordID: id)
        MemoryOSQueryCache.shared.invalidateL4()
        onChange?()
    }

    public func entity(id: String) throws -> MemoryOSEntity? {
        try query(sql: """
        SELECT id, stable_key, entity_type, name, aliases_json, summary, confidence, created_at, updated_at, valid_from, metadata_json
        FROM memory_l4_entities WHERE id = \(quote(id)) LIMIT 1
        """).map(decodeEntity).first
    }

    public func upsert(entityStatement statement: MemoryOSEntityStatement) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l4_entity_statements
        (id, entity_id, predicate, object_entity_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json)
        VALUES (\(quote(statement.id)), \(quote(statement.entityID)), \(quote(statement.predicate.rawValue)), \(quote(statement.objectEntityID)), \(quote(statement.text)), \(quote(statement.assertionKind.rawValue)), \(statement.confidence), \(quote(iso(statement.validAt))), \(quote(iso(statement.committedAt))), \(quote(json(statement.evidenceSpanIDs))), \(quote(statement.sourceArtifactID)), \(quote(json(statement.metadata))))
        """)
        try execute("DELETE FROM memory_l4_entity_statement_evidence WHERE statement_id = \(quote(statement.id));")
        for spanID in statement.evidenceSpanIDs {
            try execute("""
            INSERT INTO memory_l4_entity_statement_evidence(statement_id, span_id, strength)
            SELECT \(quote(statement.id)), \(quote(spanID)), 1.0
            WHERE EXISTS (SELECT 1 FROM memory_l0_provenance_spans WHERE id = \(quote(spanID)))
            """)
        }
        try execute("DELETE FROM memory_l4_statements_fts WHERE statement_id = \(quote(statement.id));")
        try execute("INSERT INTO memory_l4_statements_fts(statement_id, predicate, text) VALUES (\(quote(statement.id)), \(quote(statement.predicate.rawValue)), \(quote(statement.text)))")
        try enqueueSearchIndexChange(layer: "L4", recordID: statement.id)
        
        // Invalidate L4 cache
        MemoryOSQueryCache.shared.invalidateL4()
        onChange?()
    }

    public func listAllEntityStatements(ids: [String]? = nil) throws -> [MemoryOSEntityStatement] {
        try query(sql: """
        SELECT id, entity_id, predicate, object_entity_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json
        FROM memory_l4_entity_statements
        \(accountSyncIDFilter(ids))
        ORDER BY committed_at ASC, id ASC
        """).map(decodeEntityStatement)
    }

    public func deleteEntityStatement(id: String) throws {
        try execute("DELETE FROM memory_l4_entity_statements WHERE id = \(quote(id));")
        try execute("DELETE FROM memory_l4_entity_statement_evidence WHERE statement_id = \(quote(id));")
        try execute("DELETE FROM memory_l4_statements_fts WHERE statement_id = \(quote(id));")
        try enqueueSearchIndexChange(layer: "L4", recordID: id)
        MemoryOSQueryCache.shared.invalidateL4()
        onChange?()
    }

    public func entityStatements(entityID: String, limit: Int = 100) throws -> [MemoryOSEntityStatement] {
        try query(sql: """
        SELECT id, entity_id, predicate, object_entity_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json
        FROM memory_l4_entity_statements
        WHERE entity_id = \(quote(entityID))
        ORDER BY committed_at DESC, id ASC
        LIMIT \(limit)
        """).map(decodeEntityStatement)
    }

    public func entityStatement(id: String) throws -> MemoryOSEntityStatement? {
        try query(sql: """
        SELECT id, entity_id, predicate, object_entity_id, text, assertion_kind, confidence, valid_at, committed_at, evidence_span_ids_json, source_artifact_id, metadata_json
        FROM memory_l4_entity_statements
        WHERE id = \(quote(id))
        LIMIT 1
        """).map(decodeEntityStatement).first
    }

    public func searchEntitiesFTS(query: String, limit: Int = 20) throws -> [String] {
        // Check cache first
        let cache = MemoryOSQueryCache.shared
        if let cached = cache.getCachedFTSSearch(query: query, limit: limit) {
            return cached
        }
        
        let match = FTS5QuerySanitizer.sanitizeTerm(query)
        let results = try queryStrings(sql: "SELECT entity_id FROM memory_l4_entities_fts WHERE memory_l4_entities_fts MATCH \(quote(match)) LIMIT \(limit)")
        
        // Cache the result
        cache.setCachedFTSSearch(results, query: query, limit: limit)
        
        return results
    }

    // MARK: - Production operations

    public func save(artifact: MemoryOSLLMArtifactEnvelope) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_l2_processing_artifacts
        (id, processing_run_id, artifact_type, content, created_at, metadata_json)
        VALUES (\(quote(artifact.id)), \(quote(artifact.processingRunID ?? artifact.queueItemID ?? "unassigned")), \(quote(artifact.artifactType)), \(quote(artifact.rawContent)), \(quote(iso(artifact.createdAt))), \(quote(json([
            "schema_name": artifact.schemaName,
            "schema_version": String(artifact.schemaVersion),
            "model_id": artifact.modelID,
            "content_hash": artifact.contentHash,
            "queue_item_id": artifact.queueItemID ?? ""
        ].merging(artifact.metadata) { _, new in new }))))
        """)
    }

    public func save(audit event: MemoryOSAuditEvent) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_audit_events
        (id, event_type, actor, subject_id, payload_json, created_at)
        VALUES (\(quote(event.id)), \(quote(event.eventType)), \(quote(event.actor)), \(quote(event.subjectID)), \(quote(json(event.payload))), \(quote(iso(event.createdAt))))
        """)
    }

    public func save(metric: MemoryOSProcessingMetric) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_processing_metrics
        (id, metric_name, metric_value, dimensions_json, created_at)
        VALUES (\(quote(metric.id)), \(quote(metric.name)), \(metric.value), \(quote(json(metric.dimensions))), \(quote(iso(metric.createdAt))))
        """)
    }

    public func recentMetricSums(names: [String]) throws -> [String: Double] {
        guard !names.isEmpty else { return [:] }
        let nameList = names.map(quote).joined(separator: ", ")
        return try query(sql: """
        SELECT metric_name, COALESCE(SUM(metric_value), 0)
        FROM memory_processing_metrics
        WHERE metric_name IN (\(nameList))
        GROUP BY metric_name
        """).reduce(into: [:]) { partial, row in
            guard row.count >= 2 else { return }
            partial[row[0]] = Double(row[1]) ?? 0
        }
    }

    public func save(backgroundRun run: MemoryOSBackgroundRunRecord) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_background_runs
        (id, queue_item_id, kind, source, status, started_at, finished_at, model_id, iteration_count, tool_call_count, stateless_batch, error_code, error_message, metadata_json)
        VALUES (\(quote(run.id)), \(quote(run.queueItemID)), \(quote(run.kind)), \(quote(run.source)), \(quote(run.status.rawValue)), \(quote(iso(run.startedAt))), \(quote(run.finishedAt.map(iso))), \(quote(run.modelID)), \(run.iterationCount), \(run.toolCallCount), \(run.statelessBatch ? 1 : 0), \(quote(run.errorCode)), \(quote(run.errorMessage)), \(quote(json(run.metadata))))
        """)
    }

    public func save(backgroundMessage message: MemoryOSBackgroundMessageRecord) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_background_messages
        (id, run_id, sequence, role, content, tool_call_id, tool_name, metadata_json)
        VALUES (\(quote(message.id)), \(quote(message.runID)), \(message.sequence), \(quote(message.role.rawValue)), \(quote(message.content)), \(quote(message.toolCallID)), \(quote(message.toolName)), \(quote(json(message.metadata))))
        """)
    }

    public func save(backgroundToolCall call: MemoryOSBackgroundToolCallRecord) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_background_tool_calls
        (id, run_id, iteration, tool_name, arguments_json, result_json, status, started_at, finished_at, error_message, metadata_json)
        VALUES (\(quote(call.id)), \(quote(call.runID)), \(call.iteration), \(quote(call.toolName)), \(quote(call.argumentsJSON)), \(quote(call.resultJSON)), \(quote(call.status.rawValue)), \(quote(iso(call.startedAt))), \(quote(call.finishedAt.map(iso))), \(quote(call.errorMessage)), \(quote(json(call.metadata))))
        """)
    }

    public func backgroundRuns(limit: Int = 20) throws -> [MemoryOSBackgroundRunRecord] {
        try query(sql: """
        SELECT id, queue_item_id, kind, source, status, started_at, finished_at, model_id, iteration_count, tool_call_count, stateless_batch, error_code, error_message, metadata_json
        FROM memory_background_runs
        ORDER BY started_at DESC
        LIMIT \(limit)
        """).map(decodeBackgroundRun)
    }

    public func backgroundMessages(runID: String) throws -> [MemoryOSBackgroundMessageRecord] {
        try query(sql: """
        SELECT id, run_id, sequence, role, content, tool_call_id, tool_name, metadata_json
        FROM memory_background_messages
        WHERE run_id = \(quote(runID))
        ORDER BY sequence ASC
        """).map(decodeBackgroundMessage)
    }

    public func backgroundToolCalls(runID: String) throws -> [MemoryOSBackgroundToolCallRecord] {
        try query(sql: """
        SELECT id, run_id, iteration, tool_name, arguments_json, result_json, status, started_at, finished_at, error_message, metadata_json
        FROM memory_background_tool_calls
        WHERE run_id = \(quote(runID))
        ORDER BY iteration ASC, started_at ASC
        """).map(decodeBackgroundToolCall)
    }

    public func saveHealthReport(_ report: MemoryOSStoreHealthReport) throws {
        try execute("""
        INSERT OR REPLACE INTO memory_store_health_checks
        (id, status, checked_at, report_json)
        VALUES (\(quote("health:\(iso(report.checkedAt))")), \(quote(report.status.rawValue)), \(quote(iso(report.checkedAt))), \(quote(json(report))))
        """)
    }

    public func queueOperationalSnapshot(now: Date = Date()) throws -> MemoryOSQueueOperationalSnapshot {
        func count(status: MemoryOSQueueStatus) throws -> Int {
            Int(try query(sql: "SELECT COUNT(*) FROM memory_l1_processing_queue WHERE status = \(quote(status.rawValue));").first?.first ?? "0") ?? 0
        }
        let isoNow = iso(now)
        let expired = Int(try query(sql: "SELECT COUNT(*) FROM memory_l1_processing_queue WHERE status IN ('leased', 'processing') AND lease_expires_at IS NOT NULL AND lease_expires_at < \(quote(isoNow));").first?.first ?? "0") ?? 0
        return MemoryOSQueueOperationalSnapshot(pending: try count(status: .pending), leased: try count(status: .leased), processing: try count(status: .processing), retryScheduled: try count(status: .retryScheduled), succeeded: try count(status: .succeeded), failed: try count(status: .failed), deadLetter: try count(status: .deadLetter), expiredLeases: expired, checkedAt: now)
    }

    /// Permanently removes all Memory OS records, including L0-L4 data,
    /// processing queues, diagnostics, and full-text search documents.
    /// The migrated schema itself is retained so the store remains usable.
    public func clearAllMemoryData() throws {
        let dataTables = Self.requiredSchemaTables
            .subtracting(["memory_schema_migrations", "memory_account_sync_clock", "memory_account_sync_revisions"])
            .sorted()
        let deletionSQL = dataTables.map { "DELETE FROM \($0);" }.joined(separator: "\n") + """

        DELETE FROM memory_account_sync_revisions;
        UPDATE memory_account_sync_clock SET store_id = \(quote(UUID().uuidString)), revision = 0 WHERE singleton = 1;
        """

        try withDatabaseLock {
            try executeUnlocked("PRAGMA foreign_keys = OFF;")
            do {
                try executeUnlocked("BEGIN IMMEDIATE;\n\(deletionSQL)\nCOMMIT;")
                try executeUnlocked("PRAGMA foreign_keys = ON;")
                try executeUnlocked("PRAGMA wal_checkpoint(TRUNCATE);")
            } catch {
                try? executeUnlocked("ROLLBACK;")
                try? executeUnlocked("PRAGMA foreign_keys = ON;")
                throw error
            }
        }
    }

    // MARK: - Helpers exposed for repositories/tests

    public func execute(_ sql: String) throws {
        try withDatabaseLock {
            try executeUnlocked(sql)
        }
    }

    /// 合并同步专用：执行期间临时关闭外键约束。
    /// 同步数据可能引用尚未到达（或本机不存在）的父记录——例如安卓端 L2
    /// statement 的 subject 可能是自由文本/实体 id，而本表要求 subject 存在于
    /// memory_l2_nodes；REPLACE 重写已存在实体时也会先删除被引用的旧行。
    /// 这些都会触发 FOREIGN KEY constraint failed，导致同步中断。合并同步
    /// 的数据完整性由两端投影保证，外键约束只对本地管线有增量价值，故同步写入
    /// 期间放开。
    public func withForeignKeysDisabled<T>(_ body: () throws -> T) rethrows -> T {
        try withDatabaseLock { try executeUnlocked("PRAGMA foreign_keys = OFF;") }
        defer { try? withDatabaseLock { try executeUnlocked("PRAGMA foreign_keys = ON;") } }
        return try body()
    }

    public func query(sql: String) throws -> [[String]] {
        try withDatabaseLock { try queryUnlocked(sql: sql) }
    }

    private func queryUnlocked(sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteMemoryOSStoreError.prepareFailed(Self.message(db))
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
                throw SQLiteMemoryOSStoreError.stepFailed(Self.message(db))
            }
        }
        return rows
    }

    public func queryStrings(sql: String) throws -> [String] {
        try query(sql: sql).compactMap { $0.first }
    }

    private func decodeProvenanceObject(_ row: [String]) throws -> MemoryOSProvenanceObject {
        MemoryOSProvenanceObject(id: row[0], sourceType: MemoryOSSourceType(rawValue: row[1]) ?? .manual, sourceID: nilIfEmpty(row[2]), title: row[3], content: row[4], contentHash: row[5], occurredAt: try date(row[6]), ingestedAt: try date(row[7]), sessionID: nilIfEmpty(row[8]), workObjectID: nilIfEmpty(row[9]), confidentiality: MemoryOSConfidentiality(rawValue: row[10]) ?? .personal, status: MemoryOSRecordStatus(rawValue: row[11]) ?? .active, metadata: try decode([String: String].self, row[12]))
    }

    private func decodeProvenanceSpan(_ row: [String]) throws -> MemoryOSProvenanceSpan {
        MemoryOSProvenanceSpan(
            id: row[0],
            provenanceObjectID: row[1],
            startOffset: row[2].isEmpty ? nil : Int(row[2]),
            endOffset: row[3].isEmpty ? nil : Int(row[3]),
            text: row[4],
            metadata: try decode([String: String].self, row[5])
        )
    }

    private func decodeCaptureEvent(_ row: [String]) throws -> MemoryOSCaptureEvent {
        MemoryOSCaptureEvent(
            id: row[0],
            provenanceObjectID: row[1],
            eventType: row[2],
            occurredAt: try date(row[3]),
            tokenEstimate: Int(row[4]) ?? 0,
            processingState: MemoryOSQueueStatus(rawValue: row[5]) ?? .pending,
            retrievalText: nilIfEmpty(row[6]),
            normalizationStatus: MemoryOSIntentNormalizationStatus(rawValue: row[7]) ?? .notRequired,
            metadata: try decode([String: String].self, row[8])
        )
    }

    private func decodeQueueItem(_ row: [String]) throws -> MemoryOSQueueItem {
        MemoryOSQueueItem(id: row[0], kind: row[1], status: MemoryOSQueueStatus(rawValue: row[2]) ?? .pending, priority: Int(row[3]) ?? 0, payloadJSON: row[4], attemptCount: Int(row[5]) ?? 0, maxAttempts: Int(row[6]) ?? 3, nextRunAt: try date(row[7]), lockedAt: try optionalDate(row[8]), lockedBy: nilIfEmpty(row[9]), leaseExpiresAt: try optionalDate(row[10]), idempotencyKey: row[11], payloadHash: row[12], createdAt: try date(row[13]), updatedAt: try date(row[14]), errorCode: nilIfEmpty(row[15]), errorMessage: nilIfEmpty(row[16]))
    }

    private func decodeEntity(_ row: [String]) throws -> MemoryOSEntity {
        MemoryOSEntity(id: row[0], stableKey: row[1], entityType: row[2], name: row[3], aliases: try decode([String].self, row[4]), summary: row[5], confidence: Double(row[6]) ?? 0, createdAt: try date(row[7]), updatedAt: try date(row[8]), validFrom: try optionalDate(row[9]), metadata: try decode([String: String].self, row[10]))
    }

    private func decodeEntityStatement(_ row: [String]) throws -> MemoryOSEntityStatement {
        let committedAt = try date(row[8])
        return MemoryOSEntityStatement(
            id: row[0],
            entityID: row[1],
            predicate: MemoryOSL4RelationPredicate(rawValue: row[2]) ?? .relatedTo,
            objectEntityID: nilIfEmpty(row[3]),
            text: row[4],
            assertionKind: MemoryOSAssertionKind(rawValue: row[5]) ?? .observed,
            confidence: Double(row[6]) ?? 0,
            validAt: (try optionalDate(row[7])) ?? committedAt,
            committedAt: committedAt,
            evidenceSpanIDs: try decode([String].self, row[9]),
            sourceArtifactID: nilIfEmpty(row[10]),
            metadata: try decode([String: String].self, row[11])
        )
    }

    private func decodeStatement(_ row: [String]) throws -> MemoryOSStatement {
        let committedAt = try date(row[8])
        return MemoryOSStatement(
            id: row[0],
            subjectID: row[1],
            predicate: row[2],
            objectID: nilIfEmpty(row[3]),
            text: row[4],
            assertionKind: MemoryOSAssertionKind(rawValue: row[5]) ?? .observed,
            confidence: Double(row[6]) ?? 0,
            validAt: (try optionalDate(row[7])) ?? committedAt,
            committedAt: committedAt,
            evidenceSpanIDs: try decode([String].self, row[9]),
            sourceArtifactID: nilIfEmpty(row[10]),
            metadata: try decode([String: String].self, row[11])
        )
    }

    private func decodeNode(_ row: [String]) throws -> MemoryOSNode {
        MemoryOSNode(
            id: row[0],
            stableKey: row[1],
            nodeType: row[2],
            name: row[3],
            summary: row[4],
            createdAt: try date(row[5]),
            updatedAt: try date(row[6]),
            metadata: try decode([String: String].self, row[7])
        )
    }

    private func decodeBelief(_ row: [String]) throws -> MemoryOSBelief {
        MemoryOSBelief(
            id: row[0],
            statement: row[1],
            domain: row[2],
            relatedObjectNames: row[3],
            createdAt: try date(row[4]),
            updatedAt: try date(row[5])
        )
    }

    private func decodeBackgroundRun(_ row: [String]) throws -> MemoryOSBackgroundRunRecord {
        MemoryOSBackgroundRunRecord(
            id: row[0],
            queueItemID: nilIfEmpty(row[1]),
            kind: row[2],
            source: row[3],
            status: MemoryOSBackgroundRunStatus(rawValue: row[4]) ?? .failed,
            startedAt: try date(row[5]),
            finishedAt: try optionalDate(row[6]),
            modelID: nilIfEmpty(row[7]),
            iterationCount: Int(row[8]) ?? 0,
            toolCallCount: Int(row[9]) ?? 0,
            statelessBatch: row[10] != "0",
            errorCode: nilIfEmpty(row[11]),
            errorMessage: nilIfEmpty(row[12]),
            metadata: try decode([String: String].self, row[13])
        )
    }

    private func decodeBackgroundMessage(_ row: [String]) throws -> MemoryOSBackgroundMessageRecord {
        MemoryOSBackgroundMessageRecord(
            id: row[0],
            runID: row[1],
            sequence: Int(row[2]) ?? 0,
            role: MemoryOSBackgroundMessageRole(rawValue: row[3]) ?? .user,
            content: row[4],
            toolCallID: nilIfEmpty(row[5]),
            toolName: nilIfEmpty(row[6]),
            metadata: try decode([String: String].self, row[7])
        )
    }

    private func decodeBackgroundToolCall(_ row: [String]) throws -> MemoryOSBackgroundToolCallRecord {
        MemoryOSBackgroundToolCallRecord(
            id: row[0],
            runID: row[1],
            iteration: Int(row[2]) ?? 0,
            toolName: row[3],
            argumentsJSON: row[4],
            resultJSON: nilIfEmpty(row[5]),
            status: MemoryOSBackgroundToolCallStatus(rawValue: row[6]) ?? .failed,
            startedAt: try date(row[7]),
            finishedAt: try optionalDate(row[8]),
            errorMessage: nilIfEmpty(row[9]),
            metadata: try decode([String: String].self, row[10])
        )
    }

    public func json<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value), let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    public func decode<T: Decodable>(_ type: T.Type, _ value: String) throws -> T {
        guard let data = value.data(using: .utf8) else { throw SQLiteMemoryOSStoreError.decodeFailed("Invalid UTF-8") }
        do { return try decoder.decode(type, from: data) } catch { throw SQLiteMemoryOSStoreError.decodeFailed(String(describing: error)) }
    }

    public func iso(_ date: Date) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return dateFormatter.string(from: date)
    }

    public func quote(_ value: String?) -> String {
        guard let value else { return "NULL" }
        return "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private func date(_ string: String) throws -> Date {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        guard let date = dateFormatter.date(from: string) else { throw SQLiteMemoryOSStoreError.decodeFailed("Invalid date: \(string)") }
        return date
    }

    private func optionalDate(_ string: String) throws -> Date? {
        guard !string.isEmpty else { return nil }
        return try date(string)
    }

    private func nilIfEmpty(_ value: String) -> String? { value.isEmpty ? nil : value }

    private func withDatabaseLock<T>(_ operation: () throws -> T) rethrows -> T {
        databaseLock.lock()
        defer { databaseLock.unlock() }
        return try operation()
    }

    private func executeUnlocked(_ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw SQLiteMemoryOSStoreError.executeFailed(Self.message(db))
        }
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

public extension SQLiteMemoryOSStore {
    static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS memory_schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_legacy_import_runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, dry_run INTEGER NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, imported_count INTEGER NOT NULL DEFAULT 0, failed_count INTEGER NOT NULL DEFAULT 0, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_store_health_checks (id TEXT PRIMARY KEY, status TEXT NOT NULL, checked_at TEXT NOT NULL, report_json TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS memory_builtin_datasets (id TEXT PRIMARY KEY, kind TEXT NOT NULL, version TEXT NOT NULL, installed_at TEXT NOT NULL, manifest_json TEXT NOT NULL DEFAULT '{}', stats_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_audit_events (id TEXT PRIMARY KEY, event_type TEXT NOT NULL, actor TEXT NOT NULL, subject_id TEXT, payload_json TEXT NOT NULL DEFAULT '{}', created_at TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS idx_memory_audit_events_time ON memory_audit_events(created_at DESC);
    CREATE TABLE IF NOT EXISTS memory_processing_metrics (id TEXT PRIMARY KEY, metric_name TEXT NOT NULL, metric_value REAL NOT NULL, dimensions_json TEXT NOT NULL DEFAULT '{}', created_at TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS memory_error_events (id TEXT PRIMARY KEY, error_code TEXT NOT NULL, error_message TEXT NOT NULL, context_json TEXT NOT NULL DEFAULT '{}', created_at TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS idx_memory_error_events_time ON memory_error_events(created_at DESC);
    CREATE TABLE IF NOT EXISTS memory_recovery_actions (id TEXT PRIMARY KEY, action_type TEXT NOT NULL, target_id TEXT, status TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_discard_events (id TEXT PRIMARY KEY, source_type TEXT NOT NULL, source_id TEXT, reason TEXT NOT NULL, occurred_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_search_index_queue (id TEXT PRIMARY KEY, layer TEXT NOT NULL, record_id TEXT NOT NULL, operation TEXT NOT NULL, created_at TEXT NOT NULL, processed_at TEXT, status TEXT NOT NULL, error TEXT);
    CREATE INDEX IF NOT EXISTS idx_memory_search_index_queue_pending ON memory_search_index_queue(status, created_at);

    CREATE TABLE IF NOT EXISTS memory_l0_provenance_objects (id TEXT PRIMARY KEY, source_type TEXT NOT NULL, source_id TEXT, title TEXT NOT NULL, content TEXT NOT NULL, content_hash TEXT NOT NULL, occurred_at TEXT NOT NULL, ingested_at TEXT NOT NULL, session_id TEXT, work_object_id TEXT, confidentiality TEXT NOT NULL, status TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE INDEX IF NOT EXISTS idx_memory_l0_provenance_source ON memory_l0_provenance_objects(source_type, source_id);
    CREATE INDEX IF NOT EXISTS idx_memory_l0_provenance_time ON memory_l0_provenance_objects(occurred_at DESC);
    CREATE TABLE IF NOT EXISTS memory_l0_provenance_spans (id TEXT PRIMARY KEY, provenance_object_id TEXT NOT NULL, start_offset INTEGER, end_offset INTEGER, text TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(provenance_object_id) REFERENCES memory_l0_provenance_objects(id));
    CREATE INDEX IF NOT EXISTS idx_memory_l0_spans_object ON memory_l0_provenance_spans(provenance_object_id);
    CREATE TABLE IF NOT EXISTS memory_l0_derivations (id TEXT PRIMARY KEY, source_span_id TEXT NOT NULL, derived_record_id TEXT NOT NULL, derived_record_type TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l0_content_hashes (content_hash TEXT PRIMARY KEY, provenance_object_id TEXT NOT NULL, created_at TEXT NOT NULL, FOREIGN KEY(provenance_object_id) REFERENCES memory_l0_provenance_objects(id));
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l0_provenance_fts USING fts5(object_id UNINDEXED, source_type UNINDEXED, title, content, tokenize = 'unicode61 remove_diacritics 2');

    CREATE TABLE IF NOT EXISTS memory_l1_capture_events (id TEXT PRIMARY KEY, provenance_object_id TEXT NOT NULL, event_type TEXT NOT NULL, occurred_at TEXT NOT NULL, token_estimate INTEGER NOT NULL DEFAULT 0, processing_state TEXT NOT NULL, retrieval_text TEXT, normalization_status TEXT NOT NULL DEFAULT 'not_required', metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(provenance_object_id) REFERENCES memory_l0_provenance_objects(id));
    CREATE INDEX IF NOT EXISTS idx_memory_l1_capture_state ON memory_l1_capture_events(processing_state, occurred_at DESC);
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l1_retrieval_fts USING fts5(capture_event_id UNINDEXED, event_type UNINDEXED, retrieval_text, tokenize = 'unicode61 remove_diacritics 2');
    CREATE TABLE IF NOT EXISTS memory_l1_time_blocks (id TEXT PRIMARY KEY, title TEXT NOT NULL, started_at TEXT NOT NULL, ended_at TEXT NOT NULL, token_estimate INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE INDEX IF NOT EXISTS idx_memory_l1_time_blocks_status ON memory_l1_time_blocks(status, started_at DESC);
    CREATE TABLE IF NOT EXISTS memory_l1_time_block_events (time_block_id TEXT NOT NULL, capture_event_id TEXT NOT NULL, sequence INTEGER NOT NULL, PRIMARY KEY(time_block_id, capture_event_id), FOREIGN KEY(time_block_id) REFERENCES memory_l1_time_blocks(id), FOREIGN KEY(capture_event_id) REFERENCES memory_l1_capture_events(id));
    CREATE TABLE IF NOT EXISTS memory_l1_processing_queue (id TEXT PRIMARY KEY, kind TEXT NOT NULL, status TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 0, payload_json TEXT NOT NULL DEFAULT '{}', attempt_count INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, next_run_at TEXT NOT NULL, locked_at TEXT, locked_by TEXT, lease_expires_at TEXT, idempotency_key TEXT NOT NULL UNIQUE, payload_hash TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, error_code TEXT, error_message TEXT);
    CREATE INDEX IF NOT EXISTS idx_memory_l1_queue_runnable ON memory_l1_processing_queue(status, next_run_at, priority DESC);
    CREATE INDEX IF NOT EXISTS idx_memory_l1_queue_idempotency ON memory_l1_processing_queue(idempotency_key);
    CREATE TABLE IF NOT EXISTS memory_l1_queue_attempts (id TEXT PRIMARY KEY, queue_item_id TEXT NOT NULL, attempt_number INTEGER NOT NULL, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, error_code TEXT, error_message TEXT, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(queue_item_id) REFERENCES memory_l1_processing_queue(id));
    CREATE TABLE IF NOT EXISTS memory_l1_dead_letter_queue (id TEXT PRIMARY KEY, queue_item_id TEXT NOT NULL, failed_payload_json TEXT NOT NULL, error_code TEXT NOT NULL, error_message TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');

    CREATE TABLE IF NOT EXISTS memory_background_runs (id TEXT PRIMARY KEY, queue_item_id TEXT, kind TEXT NOT NULL, source TEXT NOT NULL, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, model_id TEXT, iteration_count INTEGER NOT NULL DEFAULT 0, tool_call_count INTEGER NOT NULL DEFAULT 0, stateless_batch INTEGER NOT NULL DEFAULT 1, error_code TEXT, error_message TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_background_messages (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, sequence INTEGER NOT NULL, role TEXT NOT NULL, content TEXT NOT NULL, tool_call_id TEXT, tool_name TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_background_tool_calls (id TEXT PRIMARY KEY, run_id TEXT NOT NULL, iteration INTEGER NOT NULL, tool_name TEXT NOT NULL, arguments_json TEXT NOT NULL, result_json TEXT, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, error_message TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE INDEX IF NOT EXISTS idx_memory_background_runs_queue ON memory_background_runs(queue_item_id, kind, status, started_at);
    CREATE INDEX IF NOT EXISTS idx_memory_background_messages_run ON memory_background_messages(run_id, sequence);
    CREATE INDEX IF NOT EXISTS idx_memory_background_tool_calls_run ON memory_background_tool_calls(run_id, iteration);

    CREATE TABLE IF NOT EXISTS memory_l2_nodes (id TEXT PRIMARY KEY, stable_key TEXT NOT NULL UNIQUE, node_type TEXT NOT NULL, name TEXT NOT NULL, summary TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE INDEX IF NOT EXISTS idx_memory_l2_nodes_key ON memory_l2_nodes(stable_key);
    CREATE TABLE IF NOT EXISTS memory_l2_edges (id TEXT PRIMARY KEY, subject_id TEXT NOT NULL, predicate TEXT NOT NULL, object_id TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(subject_id) REFERENCES memory_l2_nodes(id), FOREIGN KEY(object_id) REFERENCES memory_l2_nodes(id));
    CREATE TABLE IF NOT EXISTS memory_l2_statements (id TEXT PRIMARY KEY, subject_id TEXT NOT NULL, predicate TEXT NOT NULL, object_id TEXT, text TEXT NOT NULL, assertion_kind TEXT NOT NULL, confidence REAL NOT NULL, valid_at TEXT NOT NULL, committed_at TEXT NOT NULL, evidence_span_ids_json TEXT NOT NULL DEFAULT '[]', source_artifact_id TEXT, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(subject_id) REFERENCES memory_l2_nodes(id));
    CREATE INDEX IF NOT EXISTS idx_memory_l2_statements_subject ON memory_l2_statements(subject_id, committed_at DESC);
    CREATE INDEX IF NOT EXISTS idx_memory_l2_statements_temporal ON memory_l2_statements(subject_id, predicate, valid_at DESC, confidence DESC, committed_at DESC);
    CREATE TABLE IF NOT EXISTS memory_l2_episodes (id TEXT PRIMARY KEY, provenance_object_id TEXT, title TEXT NOT NULL, summary TEXT NOT NULL, occurred_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l2_processing_runs (id TEXT PRIMARY KEY, queue_item_id TEXT, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l2_processing_artifacts (id TEXT PRIMARY KEY, processing_run_id TEXT NOT NULL, artifact_type TEXT NOT NULL, content TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l2_projections (id TEXT PRIMARY KEY, projection_key TEXT NOT NULL UNIQUE, title TEXT NOT NULL, content TEXT NOT NULL, refreshed_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l2_projection_items (projection_id TEXT NOT NULL, statement_id TEXT NOT NULL, sequence INTEGER NOT NULL, PRIMARY KEY(projection_id, statement_id));
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l2_nodes_fts USING fts5(node_id UNINDEXED, node_type UNINDEXED, name, summary, tokenize = 'unicode61 remove_diacritics 2');
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l2_statements_fts USING fts5(statement_id UNINDEXED, predicate UNINDEXED, text, tokenize = 'unicode61 remove_diacritics 2');

    CREATE TABLE IF NOT EXISTS memory_l3_beliefs (id TEXT PRIMARY KEY, statement TEXT NOT NULL, domain TEXT NOT NULL DEFAULT 'general-knowledge', related_object_names TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS idx_memory_l3_beliefs_domain ON memory_l3_beliefs(domain);
    CREATE INDEX IF NOT EXISTS idx_memory_l3_beliefs_updated_at ON memory_l3_beliefs(updated_at DESC);
    CREATE TABLE IF NOT EXISTS memory_l3_belief_evidence (belief_id TEXT NOT NULL, statement_id TEXT NOT NULL, strength REAL NOT NULL DEFAULT 1.0, PRIMARY KEY(belief_id, statement_id));
    CREATE INDEX IF NOT EXISTS idx_memory_l3_belief_evidence_belief ON memory_l3_belief_evidence(belief_id);
    CREATE TABLE IF NOT EXISTS memory_l3_belief_relations (id TEXT PRIMARY KEY, source_belief_id TEXT NOT NULL, target_belief_id TEXT NOT NULL, relation_type TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l3_promotion_records (id TEXT PRIMARY KEY, source_record_id TEXT NOT NULL, target_belief_id TEXT NOT NULL, promotion_reason TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l3_beliefs_fts USING fts5(belief_id UNINDEXED, statement, tokenize = 'unicode61 remove_diacritics 2');

    CREATE TABLE IF NOT EXISTS memory_l4_entities (id TEXT PRIMARY KEY, stable_key TEXT NOT NULL UNIQUE, entity_type TEXT NOT NULL, name TEXT NOT NULL, aliases_json TEXT NOT NULL DEFAULT '[]', summary TEXT NOT NULL DEFAULT '', confidence REAL NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, valid_from TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE INDEX IF NOT EXISTS idx_memory_l4_entities_key ON memory_l4_entities(stable_key);
    CREATE TABLE IF NOT EXISTS memory_l4_entity_aliases (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, alias TEXT NOT NULL, normalized_alias TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(entity_id) REFERENCES memory_l4_entities(id));
    CREATE INDEX IF NOT EXISTS idx_memory_l4_aliases_entity ON memory_l4_entity_aliases(entity_id, normalized_alias);
    CREATE TABLE IF NOT EXISTS memory_l4_entity_statements (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, predicate TEXT NOT NULL, object_entity_id TEXT, text TEXT NOT NULL, assertion_kind TEXT NOT NULL, confidence REAL NOT NULL, valid_at TEXT NOT NULL, committed_at TEXT NOT NULL, evidence_span_ids_json TEXT NOT NULL DEFAULT '[]', source_artifact_id TEXT, metadata_json TEXT NOT NULL DEFAULT '{}', FOREIGN KEY(entity_id) REFERENCES memory_l4_entities(id));
    CREATE INDEX IF NOT EXISTS idx_memory_l4_statements_entity ON memory_l4_entity_statements(entity_id, committed_at DESC);
    CREATE TABLE IF NOT EXISTS memory_l4_entity_statement_evidence (statement_id TEXT NOT NULL, span_id TEXT NOT NULL, strength REAL NOT NULL DEFAULT 1.0, PRIMARY KEY(statement_id, span_id));
    CREATE INDEX IF NOT EXISTS idx_memory_l4_statement_evidence_statement ON memory_l4_entity_statement_evidence(statement_id);
    CREATE TABLE IF NOT EXISTS memory_l4_archive_runs (id TEXT PRIMARY KEY, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l4_archive_statement_links (archive_run_id TEXT NOT NULL, statement_id TEXT NOT NULL, PRIMARY KEY(archive_run_id, statement_id));
    CREATE TABLE IF NOT EXISTS memory_l4_merge_events (id TEXT PRIMARY KEY, source_entity_id TEXT NOT NULL, target_entity_id TEXT NOT NULL, reason TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE TABLE IF NOT EXISTS memory_l4_split_events (id TEXT PRIMARY KEY, source_entity_id TEXT NOT NULL, new_entity_ids_json TEXT NOT NULL, reason TEXT NOT NULL, created_at TEXT NOT NULL, metadata_json TEXT NOT NULL DEFAULT '{}');
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l4_entities_fts USING fts5(entity_id UNINDEXED, entity_type UNINDEXED, name, aliases, summary, tokenize = 'unicode61 remove_diacritics 2');
    CREATE VIRTUAL TABLE IF NOT EXISTS memory_l4_statements_fts USING fts5(statement_id UNINDEXED, predicate UNINDEXED, text, tokenize = 'unicode61 remove_diacritics 2');
    """
}
