#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

private actor SyncTrace {
    var values=[String]()
    func add(_ value:String) {values.append(value)}
}
@MainActor final class FinanceSyncSchedulerTests:XCTestCase {
    func testDeviceCheckPullMergeUploadAndFollowupOrder() async throws {
        let trace=SyncTrace()
        let scheduler=FinanceSyncScheduler(.init(authorized:{true},
            validateDevice:{await trace.add("device")},pull:{await trace.add("pull")},
            merge:{await trace.add("merge")},upload:{await trace.add("upload")},transient:{_ in false}))
        scheduler.signal(.backgroundWindow)
        for _ in 0..<100 where scheduler.running {try await Task.sleep(for:.milliseconds(10))}
        let values=await trace.values
        XCTAssertEqual(values,["device","pull","merge","upload","pull","merge"])
        XCTAssertFalse(scheduler.running)
    }
    func testAuthenticationFailurePausesUntilNewGrantAndNeverUploads() async throws {
        let trace=SyncTrace()
        let scheduler=FinanceSyncScheduler(.init(authorized:{true},
            validateDevice:{throw FinanceError.denied},pull:{await trace.add("pull")},
            merge:{await trace.add("merge")},upload:{await trace.add("upload")},transient:{_ in false}))
        scheduler.signal(.foreground)
        for _ in 0..<100 where scheduler.running {try await Task.sleep(for:.milliseconds(10))}
        XCTAssertTrue(scheduler.paused)
        scheduler.signal(.networkRestored)
        scheduler.signal(.refresh)
        let values=await trace.values
        XCTAssertEqual(values,[])
        XCTAssertFalse(scheduler.running)
    }
}
#endif