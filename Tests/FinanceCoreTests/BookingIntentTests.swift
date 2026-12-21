#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class BookingIntentTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable { let valid: String; let invalid: [String] }
    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }
    private let clock = Clock()
    private let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["bank": .asset, "food": .expense, "salary": .income, "fees": .expense, "cash": .asset], liquid: ["bank"])
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
    private let aliases = BookingIntent.Aliases(book: "b1", revision: "r17", funding: ["bank1": "bank"],
                                                categories: ["food": "food", "salary": "salary"])

    private func sample() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "booking-intent-v1", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func open(_ enabled: Bool = true) throws -> FinanceService {
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true, bookingDraftEnabled: enabled)
        return FinanceService(isolated: journal, file: file, session: session, now: { self.clock.now() })
    }

    private func grant(_ service: FinanceService) async throws -> FinanceService.BookingGrant {
        try await service.authorizeBookingFromNativeView(scope: scope, book: journal.bookID, revision: 0, aliases: aliases)
    }

    private func request(_ service: FinanceService, _ access: FinanceService.BookingGrant) async throws -> String {
        let status = try await service.requestBooking(Data(sample().valid.utf8), scope: scope, grant: access)
        let bytes = try JSONEncoder().encode(status)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: String])
        let ref = try XCTUnwrap(status.card_ref)
        XCTAssertNotNil(UUID(uuidString: ref))
        XCTAssertEqual(result, ["action": "finance.prepare", "status": "READY", "card_ref": ref])
        return ref
    }

    func testSplitRefundAndTransfer() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        struct Cases: Decodable { let split, transfer, refund: String; let invalid: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "booking-actions-v1", withExtension: "json"))
        let samples = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
        let service = try open()
        func authorize(_ revision: Int, _ originals: [String: String]) async throws -> FinanceService.BookingGrant {
            let names = BookingIntent.Aliases(book: "b1", revision: "r17",
                funding: ["bank1": "bank", "samebank": "bank", "cash1": "cash"],
                categories: ["food": "food", "foodcopy": "food", "fees": "fees"], originals: originals)
            return try await service.authorizeBookingFromNativeView(scope: scope, book: journal.bookID,
                                                                    revision: revision, aliases: names)
        }
        func confirm(_ text: String, _ access: FinanceService.BookingGrant, _ expected: String? = nil) async throws -> String {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: access)
            let ref = try XCTUnwrap(status.card_ref)
            let card = try await service.bookingForNativeView(ref, scope: scope, grant: access)
            XCTAssertEqual(card.posting.original_tx_id, expected)
            try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)
            do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() }
            catch FinanceError.denied {}
            return card.posting.id
        }
        let first = try await authorize(0, [:])
        let source = try await confirm(samples.split, first)
        let second = try await authorize(1, ["original1": source])
        XCTAssertEqual(samples.invalid.count, 16)
        for text in samples.invalid {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: second)
            XCTAssertNil(status.card_ref, text)
        }
        let saved = try await service.snapshot()
        XCTAssertEqual(try saved.summary().expense, 3800)
        _ = try await confirm(samples.refund, second, source)
        let third = try await authorize(2, ["original1": source])
        let repeated = await service.requestBooking(Data(samples.refund.utf8), scope: scope, grant: third)
        XCTAssertNil(repeated.card_ref)
        _ = try await confirm(samples.transfer, third)
        let final = try await service.snapshot()
        XCTAssertEqual(final.history.count, 3)
        XCTAssertEqual(try final.summary().expense, 0)
        XCTAssertEqual(try final.summary().income, 0)
        XCTAssertEqual(try final.summary().balances["cash"], 3800)
        XCTAssertEqual(try final.summary().balances["bank"], -3800)
    }

    func testStrictInputsAndIndependentConfirmation() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let f = try sample()
        XCTAssertEqual(f.invalid.count, 17)
        let service = try open()
        let access = try await grant(service)
        let extras = [f.valid + "{}", f.valid.replacingOccurrences(of: "\"wechat\"", with: "null"),
                      f.valid.replacingOccurrences(of: "wechat", with: "bad/id"),
                      f.valid.replacingOccurrences(of: "\"kind\":", with: #""k\u0069nd":"income","kind":"#)]
        for text in f.invalid + extras {
            let status = await service.requestBooking(Data(text.utf8), scope: scope, grant: access)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(status)), ["status": "DENIED"])
        }
        let ref = try await request(service, access)
        let card = try await service.bookingForNativeView(ref, scope: scope, grant: access)
        XCTAssertEqual(card.channel, "wechat")
        XCTAssertNil(card.posting.strong_key)
        XCTAssertEqual(card.posting.entries, try [Entry("food", 3800), Entry("bank", -3800)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let foreign = try await grant(open())
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: foreign); XCTFail() } catch FinanceError.denied {}
        try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() } catch FinanceError.denied {}
        let saved = try await service.snapshot()
        XCTAssertEqual(saved.history.count, 1)
        XCTAssertEqual(try saved.summary().expense, 3800)
        XCTAssertEqual(saved.ledger.transactions, [card.posting])
    }

    func testCancelExpiryRevocationAndVersionBinding() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        do { _ = try await grant(open(false)); XCTFail() } catch FinanceError.denied {}
        let service = try open()
        let first = try await grant(service)
        let cancelled = try await request(service, first)
        await service.cancelBookingFromNativeView(cancelled, grant: first)
        do { try await service.confirmBookingFromNativeView(cancelled, scope: scope, grant: first); XCTFail() } catch FinanceError.denied {}
        let next = try await grant(service)
        let expired = try await request(service, next)
        clock.expire()
        do { try await service.confirmBookingFromNativeView(expired, scope: scope, grant: next); XCTFail() } catch FinanceError.denied {}
        let revised = try await grant(service)
        let stale = try await request(service, revised)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let change = try Booking(account: "bank", counterparty: "food", amount: "1", date: "2026-12-15").command(in: journal)
        let preview = try await service.prepare(change)
        _ = try await service.confirmFromNativeView(preview)
        do { try await service.confirmBookingFromNativeView(stale, scope: scope, grant: revised); XCTFail() } catch FinanceError.denied {}
        do { _ = try await grant(service); XCTFail() } catch FinanceError.denied {}
        let second = try open()
        let secondGrant = try await grant(second)
        let locked = try await request(second, secondGrant)
        second.session.revoke()
        do { try await second.confirmBookingFromNativeView(locked, scope: scope, grant: secondGrant); XCTFail() } catch FinanceError.locked {}
    }

    func testReviewRequiredAndAliasBounds() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let service = try open()
        let old = try await grant(service)
        let previous = try await request(service, old)
        let access = try await grant(service)
        let ref = try await request(service, access)
        await service.cancelBookingFromNativeView(previous, grant: old)
        do { try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access); XCTFail() }
        catch FinanceError.denied {}
        _ = try await service.bookingForNativeView(ref, scope: scope, grant: access)
        try await service.confirmBookingFromNativeView(ref, scope: scope, grant: access)

        let names = (0...100).map { String(repeating:"a",count:125) + String(format:"%03d",$0) }
        let aliases = BookingIntent.Aliases(book:"b1",revision:"r17",funding:["bank1":"bank"],
            categories:Dictionary(uniqueKeysWithValues:names.enumerated().map { ($0.element,"food"+String($0.offset)) }))
        func bytes(_ count:Int) throws -> Data {
            let fields:[String:Any] = ["business_date":"2026-12-13","account_id":"bank1","amount_minor":String(count),
                "currency":"CNY","kind":"expense","splits":names.prefix(count).map { ["category_id":$0,"amount_minor":"1"] }]
            return try JSONSerialization.data(withJSONObject:["tool":"finance.prepare","arguments":
                ["book_id":"b1","action":"create","expected_revision":"r17","fields":fields]])
        }
        var raw = try bytes(100)
        raw.append(Data(repeating:32,count:32768-raw.count))
        XCTAssertEqual(try BookingIntent(raw, aliases:aliases, currency:.CNY).manual.lines.count,100)
        raw.append(32)
        XCTAssertThrowsError(try BookingIntent(raw, aliases:aliases, currency:.CNY))
        XCTAssertThrowsError(try BookingIntent(bytes(101), aliases:aliases, currency:.CNY))
    }

    func testIncomeWithoutChannel() async throws {
        let service = try open()
        let access = try await grant(service)
        let input = try sample().valid.replacingOccurrences(of: "expense", with: "income")
            .replacingOccurrences(of: "food", with: "salary").replacingOccurrences(of: #","channel":"wechat""#, with: "")
        let status = await service.requestBooking(Data(input.utf8), scope: scope, grant: access)
        let card = try await service.bookingForNativeView(XCTUnwrap(status.card_ref), scope: scope, grant: access)
        XCTAssertNil(card.channel)
        XCTAssertEqual(card.posting.entries, try [Entry("bank", 3800), Entry("salary", -3800)])
    }
}
#endif
