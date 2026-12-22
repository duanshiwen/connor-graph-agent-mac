#if FINANCE_ISOLATED_TESTS && canImport(BackgroundTasks) && os(iOS)
@preconcurrency import BackgroundTasks
import Foundation

/// The isolated application registers at launch, with an identifier present
/// in its isolated Info.plist. No registration occurs in the release app.
@MainActor final class FinanceBackgroundWindow {
    private let identifier:String
    private let scheduler:FinanceSyncScheduler
    init(identifier:String,scheduler:FinanceSyncScheduler) {
        self.identifier=identifier;self.scheduler=scheduler
    }
    func register() -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier:identifier,using:.main) { [weak self] task in
            Task { @MainActor in
                guard let self else {task.setTaskCompleted(success:false);return}
                task.expirationHandler={ [weak scheduler=self.scheduler] in
                    Task { @MainActor in scheduler?.stop() }
                }
                self.scheduler.signal(.backgroundWindow)
                while self.scheduler.running {
                    try? await Task.sleep(for:.milliseconds(100))
                }
                task.setTaskCompleted(success:self.scheduler.completed && !self.scheduler.paused)
            }
        }
    }
    func request() throws {
        let request=BGAppRefreshTaskRequest(identifier:identifier)
        request.earliestBeginDate=Date(timeIntervalSinceNow:15*60)
        try BGTaskScheduler.shared.submit(request)
    }
    func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:identifier)
        scheduler.stop()
    }
}
#endif