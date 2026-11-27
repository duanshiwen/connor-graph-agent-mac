import Foundation

extension SyncAIConnections {
    /// Merge independent additions before a shared baseline exists; subsequent lists still delete.
    public func mergingInitialLocal(_ local: SyncAIConnections?) throws -> SyncAIConnections {
        guard let local, !local.connections.isEmpty, !connections.isEmpty,
              Set(local.connections.map(\.id)) != Set(connections.map(\.id)) else { return self }
        let localWins = local.updatedAt >= updatedAt
        var rows: [String: SyncAIConnection] = [:]
        for row in localWins ? connections + local.connections : local.connections + connections {
            guard !row.id.isEmpty else { throw CocoaError(.coderInvalidValue) }
            rows[row.id] = row
        }
        let (clock, overflow) = max(local.updatedAt, updatedAt).addingReportingOverflow(1)
        guard !overflow else { throw CocoaError(.coderInvalidValue) }
        return SyncAIConnections(connections: rows.keys.sorted().compactMap { rows[$0] },
                                 defaultConnectionId: localWins ? local.defaultConnectionId : defaultConnectionId,
                                 updatedAt: clock)
    }
}
