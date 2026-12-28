import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only. Not compiled or executed on this host.
@Suite("Scoped finance notification routes") struct AccountLedgerNotificationLinkTests {
    @Test func exactAccountAndOccurrenceRejectAmbiguousQueries() throws {
        let link = AccountLedgerNotificationLink(accountScope: "acct_alice",bookID: "book",scheduleID: "schedule_test",dueDate: "2026-01-31",noticeID: "notice_test"); let url = try #require(link.url); #expect(AccountLedgerNotificationLink.parse(url) == link); let raw = url.absoluteString
        for text in [raw + "&account=acct_bob",raw + "&unknown=1",raw + "#fragment",raw.replacingOccurrences(of: "2026-01-31",with: "2026-02-29"),raw.replacingOccurrences(of: "book=book",with: "book=%GG"),raw.replacingOccurrences(of: "notice=notice_test",with: "notice="),raw.replacingOccurrences(of: "connor://open/",with: "https://open/"),raw.replacingOccurrences(of: "connor://open/",with: "connor://user@open/"),raw.replacingOccurrences(of: "connor://open/",with: "connor://open:123/"),raw.replacingOccurrences(of: "account=acct_alice",with: "account=acct_alice%00")] { if let bad = URL(string: text) { #expect(AccountLedgerNotificationLink.parse(bad) == nil) } }
    }
    @Test @MainActor func coldLaunchInboxPreservesNewerUnconsumedTarget() throws {
        let first = try #require(AccountLedgerNotificationLink(accountScope: "acct_alice",bookID: "book",scheduleID: "schedule_test",dueDate: "2026-01-31",noticeID: "notice_first").url).absoluteString
        let second = try #require(AccountLedgerNotificationLink(accountScope: "acct_alice",bookID: "book",scheduleID: "schedule_test",dueDate: "2026-01-31",noticeID: "notice_second").url).absoluteString; let inbox = AccountLedgerNotificationInbox.shared; defer { inbox.consume(second) }; inbox.offer(first); inbox.offer(second); inbox.consume(first); #expect(inbox.pendingURL == second); inbox.replay(); #expect(inbox.pendingURL == second); inbox.consume(second); #expect(inbox.pendingURL == nil)
    }
}
