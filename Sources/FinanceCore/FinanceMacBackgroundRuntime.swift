#if FINANCE_ISOLATED_TESTS && os(macOS)
@preconcurrency import Foundation

@MainActor package enum FinanceBackgroundRuntime {
    private static var worker:FinanceCiphertextWorker?
    private static var activity:NSBackgroundActivityScheduler?
    private static var cancelCurrent:(()->Void)?
    private static var generation=UUID()
    static func install(_ value:FinanceCiphertextWorker?) {
        revoke();worker=value
    }
    static func request() throws {
        guard worker != nil else {throw FinanceError.denied}
        activity?.invalidate()
        let token=UUID();generation=token
        let timer=NSBackgroundActivityScheduler(identifier:"com.connor.finance.isolated.refresh")
        timer.interval=900;timer.tolerance=300;timer.repeats=true;timer.qualityOfService = .utility
        activity=timer
        timer.schedule { completion in
            Task { @MainActor in
                guard generation==token,let worker,activity?.shouldDefer==false else {
                    completion(.deferred);return
                }
                completion(await performWindow() ? .finished:.deferred)
            }
        }
    }
    static func performWindow() async -> Bool {
        guard let worker else {return false}
        let token=generation
        cancelCurrent?()
        let work=Task {try await worker.receive()}
        cancelCurrent={work.cancel()}
        // Preserve cancellation down to the ciphertext worker even when its
        // injected transport does not itself cancel immediately.
        return await withTaskCancellationHandler {
            do {
                try await work.value
                return generation==token && !Task.isCancelled
            }catch{return false}
        } onCancel:{work.cancel()}
    }
    static func revoke() {
        generation=UUID();cancelCurrent?();cancelCurrent=nil
        activity?.invalidate();activity=nil;worker=nil
    }
}
#endif