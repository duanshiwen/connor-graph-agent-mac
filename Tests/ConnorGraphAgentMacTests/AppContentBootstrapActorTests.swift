import Foundation
import Testing
import ConnorGraphAppSupport
@testable import ConnorGraphAgentMac

@Suite("App Content Bootstrap Actor Tests")
struct AppContentBootstrapActorTests {

    @Test func loadsIndependentDomains() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("connor-content-bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppStoragePaths(applicationSupportDirectory: root)
        try paths.ensureDirectoryHierarchy()

        let snapshot = await AppContentBootstrapActor().load(paths: paths, governanceConfig: .default)

        #expect(snapshot.productOS.value != nil)
        #expect(snapshot.tasks.value != nil)
        #expect(snapshot.browserHistory.value != nil)
    }
}
