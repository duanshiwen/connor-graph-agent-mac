import Foundation
import ConnorGraphCore
import ConnorGraphAppSupport

struct StartupDomainResult<Value: Sendable>: Sendable {
    let value: Value?
    let failureMessage: String?

    static func success(_ value: Value) -> Self {
        Self(value: value, failureMessage: nil)
    }

    static func failure(_ error: Error) -> Self {
        Self(value: nil, failureMessage: String(describing: error))
    }
}

struct ProductOSContentSnapshot: Sendable {
    let registry: ProductOSRegistrySnapshot
    let automationConfig: ProductOSAutomationConfig
    let triggerRecords: [ProductOSAutomationTriggerRecord]
    let executionHistory: [ProductOSAutomationExecutionHistoryRecord]
}


struct AppContentBootstrapSnapshot: Sendable {
    let productOS: StartupDomainResult<ProductOSContentSnapshot>
    let tasks: StartupDomainResult<TaskManagementUIPresentation>
    let browserHistory: StartupDomainResult<[BrowserHistoryRecord]>
}

actor AppContentBootstrapActor {
    func load(paths: AppStoragePaths, governanceConfig: AppSessionGovernanceConfig) async -> AppContentBootstrapSnapshot {
        async let productOS = Self.loadProductOS(paths: paths, governanceConfig: governanceConfig)
        async let tasks = Self.loadTasks(paths: paths)
        async let browserHistory = Self.loadBrowserHistory(paths: paths)
        return await AppContentBootstrapSnapshot(
            productOS: productOS,
            tasks: tasks,
            browserHistory: browserHistory
        )
    }

    private nonisolated static func loadProductOS(
        paths: AppStoragePaths,
        governanceConfig: AppSessionGovernanceConfig
    ) -> StartupDomainResult<ProductOSContentSnapshot> {
        do {
            let registryRepository = AppProductOSRegistryRepository(storagePaths: paths)
            let automationRepository = AppProductOSAutomationRepository(storagePaths: paths)
            return .success(ProductOSContentSnapshot(
                registry: try registryRepository.loadOrCreateDefault(),
                automationConfig: try automationRepository.loadOrCreateDefault(governanceConfig: governanceConfig),
                triggerRecords: try automationRepository.loadRecentTriggerRecords(),
                executionHistory: try automationRepository.loadRecentExecutionHistory()
            ))
        } catch { return .failure(error) }
    }

    private nonisolated static func loadTasks(paths: AppStoragePaths) -> StartupDomainResult<TaskManagementUIPresentation> {
        do {
            let repository = AppTaskManagementRepository(storagePaths: paths)
            let tasks = try repository.loadOrCreateDefault()
            let history = try repository.loadRunHistory(taskID: nil, limit: 100)
            return .success(TaskManagementUIPresentation.build(tasks: tasks, runHistory: history))
        } catch { return .failure(error) }
    }



    private nonisolated static func loadBrowserHistory(paths: AppStoragePaths) -> StartupDomainResult<[BrowserHistoryRecord]> {
        .success(BrowserHistoryStore(historyURL: paths.browserHistoryURL).loadHistoryPage(pageSize: 50).records)
    }
}
