#if FINANCE_ISOLATED_TESTS && canImport(BackgroundTasks) && os(iOS)
@preconcurrency import BackgroundTasks
import Foundation

@MainActor package enum FinanceBackgroundRuntime {
    static let identifier="com.connor.finance.isolated.refresh"
    private static var worker:FinanceCiphertextWorker?
    static func install(_ value:FinanceCiphertextWorker?) { worker=value }
    package static func launch() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier:identifier,using:.main) { background in
            let work=Task { @MainActor in
                guard let worker else {background.setTaskCompleted(success:false);return}
                do {
                    try await worker.receive()
                    try Task.checkCancellation()
                    background.setTaskCompleted(success:true)
                } catch { background.setTaskCompleted(success:false) }
            }
            background.expirationHandler={work.cancel()}
        }
    }
    static func request() throws {
        guard worker != nil else {throw FinanceError.denied}
        let task=BGAppRefreshTaskRequest(identifier:identifier)
        task.earliestBeginDate=Date(timeIntervalSinceNow:900)
        try BGTaskScheduler.shared.submit(task)
    }
    static func revoke() {
        worker=nil
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier)
    }
}
#endif