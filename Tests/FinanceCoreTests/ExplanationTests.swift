#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class ExplanationTests: XCTestCase, @unchecked Sendable {
    private struct Base: Decodable {
        let accounts: [String: AccountKind]
        let transactions: [Posting]
    }
    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }
    private actor Recorder {
        var requests = [[String: String]]()
        func reply(_ fields: [String: String]) -> String {
            requests.append(fields)
            return #"["CNFA0001",[["value",["f1"]]]]"#
        }
    }
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let clock = Clock()
    private let recorder = Recorder()
    private let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)

    private func make(_ adapter: FinanceService.ExplanationAdapter?, session: FinanceSession? = nil) throws -> FinanceService {
        let session = try session ?? FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "budgets-v1", withExtension: "json"))
        let base = try JSONDecoder().decode(Base.self, from: Data(contentsOf: url))
        var book = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: base.accounts, liquid: ["bank"])
        var rows = base.transactions
        rows[0].note = "synthetic-private-merchant"
        rows[0].strong_key = "synthetic-private-key"
        let changes = rows.map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: changes), sync: false)
        return FinanceService(isolated: book, file: file, session: session, explanation: adapter, now: { self.clock.now() })
    }

    private func grant(_ service: FinanceService) async throws -> FinanceService.InferenceGrant {
        let book = try await service.snapshot()
        let read = try await service.authorizeSummaryFromNativeView(scope: scope, book: book.bookID)
        return try await service.authorizeInferenceFromNativeView(read)
    }

    private func draft(_ service: FinanceService) async throws -> FinanceService.ExplanationPreview {
        let access = try await grant(service)
        return try await service.previewExplanation(access, from: "2024-01-01", until: "2024-04-01", metrics: [.expense, .surplus])
    }

    private func denied(_ service: FinanceService, _ preview: FinanceService.ExplanationPreview) async throws {
        do { _ = try await service.confirmExplanationFromNativeView(preview); XCTFail() } catch FinanceError.denied {}
    }

    func testExactMinimalSingleUseRequest() async throws {
        let service = try make(.init(isolated: true, inferenceAllowed: true) { await self.recorder.reply($0) })
        let preview = try await draft(service)
        var expected = ["from": "2024-01-01", "until": "2024-04-01", "currency": "CNY",
                        "expense": "25000", "surplus": "-25000"]
        expected["answer_protocol"]="CNFA0001"
        expected["facts"]=preview.fields["facts"]
        XCTAssertEqual(preview.fields, expected)
        XCTAssertEqual(preview.facts.map(\.amount_minor),["25000","-25000"])
        let reply = try await service.confirmExplanationFromNativeView(preview)
        XCTAssertTrue(reply.contains("25000"))
        let answer=await service.currentAnswerReceipt()
        let receipt=try XCTUnwrap(answer)
        let basis=await service.answerBasis(receipt,index:0)
        XCTAssertTrue(basis?.contains("expense") == true)
        XCTAssertFalse(basis?.contains("synthetic-private-merchant") == true)
        try await denied(service, preview)
        let requests = await recorder.requests
        XCTAssertEqual(requests, [expected])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testPermissionExpiryCancellationVersionAndLock() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        for adapter in [nil, FinanceService.ExplanationAdapter(isolated: false, inferenceAllowed: true) { _ in "" },
                        .init(isolated: true, inferenceAllowed: false) { _ in "" }] {
            do { _ = try await draft(make(adapter)); XCTFail() } catch FinanceError.denied {}
        }
        let service = try make(.init(isolated: true, inferenceAllowed: true) { await self.recorder.reply($0) })
        let access = try await grant(service)
        do {
            _ = try await service.previewExplanation(access, from: "2024-01-01", until: "2024-04-01", metrics: [])
            XCTFail()
        } catch FinanceError.denied {}
        let cancelled = try await draft(service)
        await service.cancelExplanation(cancelled)
        try await denied(service, cancelled)
        let expired = try await draft(service)
        clock.expire()
        try await denied(service, expired)
        let revoked = try await draft(service)
        await service.revokeSummaryAccess()
        try await denied(service, revoked)
        let changed = try await draft(service)
        let book = try await service.snapshot()
        let command = try Booking(account: "bank", counterparty: "food", amount: "1", date: "2024-01-01").command(in: book)
        let mutation = try await service.prepare(command)
        _ = try await service.confirmFromNativeView(mutation)
        try await denied(service, changed)
        let locked = try await draft(service)
        service.session.revoke()
        try await denied(service, locked)
        let requests = await recorder.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testRevokeDuringCallAndFixedFailureWithoutRetry() async throws {
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: false)
        let service = try make(.init(isolated: true, inferenceAllowed: true) { fields in
            session.revoke()
            return await self.recorder.reply(fields)
        }, session: session)
        try await denied(service, draft(service))
        let failure = try make(.init(isolated: true, inferenceAllowed: true) { fields in
            _ = await self.recorder.reply(fields)
            throw NSError(domain: "synthetic-secret", code: 1)
        })
        let preview = try await draft(failure)
        try await denied(failure, preview)
        try await denied(failure, preview)
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 2)
    }
}
#endif
