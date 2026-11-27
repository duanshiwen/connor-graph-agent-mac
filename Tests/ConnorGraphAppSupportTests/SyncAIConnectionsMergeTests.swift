import Testing
import ConnorGraphAppSupport

@Test func firstAIConnectionReceiptPreservesIndependentAdditions() throws {
    func row(_ id: String, name: String = "") -> SyncAIConnection {
        SyncAIConnection(id: id, name: name, protocol: "openai_chat", baseURL: "https://example.test/v1", models: ["a", "b"], defaultModel: "a", apiKey: "fixture-key", authMode: "api_key", updatedAt: 1000)
    }
    for localTime: Int64 in [1000, 3000] {
        let local = SyncAIConnections(connections: [row("local"), row("shared", name: "local")], defaultConnectionId: "local", updatedAt: localTime)
        let remote = SyncAIConnections(connections: [row("cloud"), row("shared", name: "cloud")], defaultConnectionId: "cloud", updatedAt: 2000)
        let merged = try remote.mergingInitialLocal(local)
        let winner = localTime >= 2000 ? "local" : "cloud"
        #expect(merged.connections.map(\.id) == ["cloud", "local", "shared"])
        #expect(merged.connections.last?.name == winner)
        #expect(merged.defaultConnectionId == winner)
        #expect(merged.updatedAt == max(localTime, 2000) + 1)
        let clear = SyncAIConnections(connections: [], defaultConnectionId: "", updatedAt: 4000)
        #expect(try clear.mergingInitialLocal(local) == clear)
        #expect(try remote.mergingInitialLocal(nil) == remote)
        #expect(merged.connections.first?.models == ["a", "b"])
    }
}
