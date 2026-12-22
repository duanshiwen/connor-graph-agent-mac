import Foundation
import Testing
import ConnorGraphCore
import ConnorGraphAppSupport

@Suite("Product OS Phase 4 Tests")
struct ProductOSPhase4Tests {
    @Test func productOSRegistrySeedsSourcesAndDirectoriesUnderSingleHomeRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppStoragePaths(applicationSupportDirectory: root)
        let repository = AppProductOSRegistryRepository(storagePaths: paths)

        let snapshot = try repository.loadOrCreateDefault()

        #expect(snapshot.schemaVersion == 1)
        #expect(snapshot.sources.contains { $0.id == "local-filesystem" })
        #expect(FileManager.default.fileExists(atPath: repository.registryURL.path))
        #expect(FileManager.default.fileExists(atPath: paths.sourcesDirectory.appendingPathComponent("local-filesystem", isDirectory: true).path))
        #expect(paths.sourcesDirectory.path.contains("workspace") == false)
    }

    @Test func savingAnActiveSourcePreservesRetiredDataWithoutRegisteringIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = AppProductOSRegistryRepository(storagePaths: AppStoragePaths(applicationSupportDirectory: root))
        _ = try repository.loadOrCreateDefault()
        let data = try Data(contentsOf: repository.registryURL)
        var raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var sources = try #require(raw["sources"] as? [[String: Any]])
        var archived = try #require(sources.first)
        archived["kind"] = "mcp"
        archived["id"] = "retired-source"
        sources.append(archived)
        raw["sources"] = sources
        raw["skills"] = [["id": "retired-profile"]]
        try JSONSerialization.data(withJSONObject: raw).write(to: repository.registryURL)

        let active = try repository.setSourceStatus(id: "local-filesystem", status: .needsReview)
        #expect(active.sources.map(\.id) == ["local-filesystem"])
        let saved = try Data(contentsOf: repository.registryURL)
        let preserved = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect((preserved["sources"] as? [[String: Any]])?.count == 2)
        #expect((preserved["skills"] as? [[String: String]])?.first?["id"] == "retired-profile")
    }

    @Test func productOSRegistryRejectsDuplicateIDsAndAllowAllPolicies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = AppProductOSRegistryRepository(storagePaths: AppStoragePaths(applicationSupportDirectory: root))

        var duplicate = ProductOSRegistrySnapshot.default
        duplicate.sources.append(duplicate.sources[0])
        #expect(throws: AppProductOSRegistryError.self) {
            try repository.save(duplicate)
        }

        var unsafeSource = ProductOSRegistrySnapshot.default
        unsafeSource.sources[0].graphWritePolicy = .allowAll
        #expect(throws: AppProductOSRegistryError.self) {
            try repository.save(unsafeSource)
        }

    }

    @Test func productOSRegistryPersistsSourceStatusChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = AppProductOSRegistryRepository(storagePaths: AppStoragePaths(applicationSupportDirectory: root))

        _ = try repository.loadOrCreateDefault()
        let afterSource = try repository.setSourceStatus(id: "local-filesystem", status: .needsReview)
        #expect(afterSource.sources.first { $0.id == "local-filesystem" }?.status == .needsReview)


        let reloaded = try repository.loadOrCreateDefault()
        #expect(reloaded.sources.first { $0.id == "local-filesystem" }?.status == .needsReview)
    }
}
