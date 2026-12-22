#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class JournalCSVTests: XCTestCase, @unchecked Sendable {
    private struct Cycle: Decodable {
        let accounts: [String: AccountKind]
        let liquid: Set<String>
        let transactions: [Posting]
    }
    private struct Expected: Decodable {
        let from, until: String
        let columns: [JournalCSV.Column]
        let rows: Int
        let full, masked: String
    }
    private final class Memory: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        private var writes = [Data]()
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
        func output() -> [Data] { mutex.withLock { writes } }
        func write(_ data: Data) { mutex.withLock { writes.append(data) } }
    }
    private let memory = Memory()
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())

    private func sample() throws -> (Journal, Expected) {
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json")))
        }
        let cycle = try JSONDecoder().decode(Cycle.self, from: data("month-cycle-v1"))
        let expected = try JSONDecoder().decode(Expected.self, from: data("csv-report-v1"))
        var book = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: cycle.accounts, liquid: cycle.liquid)
        let changes = cycle.transactions.reversed().map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: changes), sync: false)
        return (book, expected)
    }

    private func open(_ journal: Journal, enabled: Bool) throws -> FinanceService {
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: financeID(), epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true, csvExportEnabled: enabled)
        return FinanceService(isolated: journal, file: file, session: session, now: { self.memory.now() })
    }

    func testPrivateColumnsAreLocalAndOptIn() throws {
        var book=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let manual=ManualPosting(kind:.expense,funding:"bank",date:"2024-02-29",lines:[.init(account:"food",minor:"10")],
                                 note:"甲,乙",privateMerchant:"本机商家",paymentChannel:"本机钱包")
        let command=try manual.command(in:book)
        _=try book.apply(command,sync:false)
        var options=JournalCSV(from:"2024-02-01",until:"2024-03-01",mode:.full)
        func output() throws -> String { String(decoding:try options.generate(in:book).bytes,as:UTF8.self) }
        XCTAssertFalse(try output().contains("本机"))
        options.columns=[.merchant,.paymentChannel,.note]
        XCTAssertTrue(try output().contains(#""本机商家","本机钱包","甲,乙""#))
        options.mode = .masked
        XCTAssertFalse(try output().contains("本机"))
        var unsafe=manual
        unsafe.paymentChannel="＝1+1"
        _=try book.apply(unsafe.command(in:book),sync:false)
        options.mode = .full
        XCTAssertThrowsError(try output())
    }

    func testFullMaskedAndOrderedBytes() async throws {
        let (book, expected) = try sample()
        let service = try open(book, enabled: true)
        let target = CSVSaveTarget.memory { self.memory.write($0) }
        for mode in [JournalCSV.Mode.full, .masked] {
            let value = JournalCSV(from: expected.from, until: expected.until, columns: expected.columns, mode: mode)
            let preview = try await service.previewCSV(value, book: book.bookID, revision: 1)
            XCTAssertEqual(preview.rows, expected.rows)
            try await service.confirmCSVFromNativeView(preview, target: target)
            do { try await service.confirmCSVFromNativeView(preview, target: target); XCTFail() } catch FinanceError.stale {}
            let bytes = try XCTUnwrap(memory.output().last)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, mode == .full ? expected.full : expected.masked)
        }
        XCTAssertEqual(memory.output().count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testUnsafeIdentifiersEscapingAndColumns() throws {
        var options = JournalCSV(from: "2024-01-01", until: "2024-02-01", columns: [.account, .id], mode: .full)
        func csv(_ account: String, _ id: String) throws -> Data {
            var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, account: .expense], liquid: [])
            let tx = try Posting(id: id, business_date: "2024-01-01", entries: [Entry(account, 1), Entry("bank", -1)],
                                 strong_key: "secret", note: "secret")
            journal.ledger.transactions = [tx]
            return try options.generate(in: journal).bytes
        }
        let escaped = try csv("a,\"b", "x")
        XCTAssertEqual(String(decoding: escaped, as: UTF8.self), "\"account\",\"transaction_id\"\r\n\"a,\"\"b\",\"x\"\r\n\"bank\",\"x\"\r\n")
        for bad in ["=1", "+1", "-1", "@a", "＝1", "＋2", "－1", "＠x", " a", "a ", "a\u{7f}", "a\nb"] {
            XCTAssertThrowsError(try csv(bad, "x"))
            XCTAssertThrowsError(try csv("a", bad))
        }
        options.mode = .masked
        _ = try csv("+a", "@x")
        options.columns = [.id, .id]
        XCTAssertThrowsError(try csv("a", "x"))
        options.columns = []
        XCTAssertThrowsError(try csv("a", "x"))
    }

    func testApprovedColumnOrderMaskAndNativeSaveTarget() async throws {
        defer { try? FileManager.default.removeItem(at:file) }
        let (book,expected)=try sample()
        let service=try open(book,enabled:true)
        let columns:[JournalCSV.Column]=[.date,.category,.account,.amount,.currency]
        let options=JournalCSV(from:expected.from,until:expected.until,columns:columns,mode:.masked)
        let target=CSVSaveTarget.memory { self.memory.write($0) }
        func authorize() async throws -> FinanceService.ExportGrant {
            try await service.authorizeExportFromNativeView(alias:"b1",options:options,book:book.bookID,revision:1,target:target)
        }
        let raw=#"{"tool":"finance.export.prepare","arguments":{"book_id":"b1","range":{"from":"2026-12-01","to_exclusive":"2027-01-01"},"columns":["business_date","category","account","amount_minor","currency"],"masking":"masked"}}"#
        for invalid in ["full","masked\",\"path\":\"untrusted"] {
            let response=try await service.requestExport(Data(raw.replacingOccurrences(of:"masked",with:invalid).utf8),grant:authorize())
            XCTAssertNil(response.card_ref)
        }
        let grant=try await authorize()
        let result=await service.requestExport(Data(raw.utf8),grant:grant)
        let ref=try XCTUnwrap(result.card_ref)
        do { try await service.confirmExportFromNativeView(ref,grant:grant);XCTFail() } catch FinanceError.denied {}
        let detail=try await service.reviewExportFromNativeView(ref,grant:grant)
        XCTAssertTrue(detail.contains("明文"))
        XCTAssertTrue(memory.output().isEmpty)
        try await service.confirmExportFromNativeView(ref,grant:grant)
        let output=try XCTUnwrap(memory.output().first)
        let text=String(decoding:output,as:UTF8.self)
        XCTAssertTrue(text.contains("\"***\",\"***\",\"-"))
        XCTAssertFalse(text.contains("bank"))
        XCTAssertEqual(output,try options.generate(in:book).bytes)
    }

    func testCancellationRevocationVersionPermissionAndFailure() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let (book, expected) = try sample()
        let value = JournalCSV(from: expected.from, until: expected.until)
        let service = try open(book, enabled: true), denied = try open(book, enabled: false)
        let target = CSVSaveTarget.memory { self.memory.write($0) }
        let read = try await denied.previewCSV(value, book: book.bookID, revision: 1)
        do { try await denied.confirmCSVFromNativeView(read, target: target); XCTFail() } catch FinanceError.denied {}
        let expired = try await service.previewCSV(value, book: book.bookID, revision: 1)
        memory.expire()
        do { try await service.confirmCSVFromNativeView(expired, target: target); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await service.previewCSV(value, book: book.bookID, revision: 1)
        await service.cancelCSV(cancelled)
        do { try await service.confirmCSVFromNativeView(cancelled, target: target); XCTFail() } catch FinanceError.stale {}
        let failed = try await service.previewCSV(value, book: book.bookID, revision: 1)
        do { try await service.confirmCSVFromNativeView(failed, target: .memory { _ in throw FinanceError.overflow }); XCTFail() }
        catch FinanceError.overflow {}
        do { try await service.confirmCSVFromNativeView(failed, target: target); XCTFail() } catch FinanceError.stale {}
        let old = try await service.previewCSV(value, book: book.bookID, revision: 1)
        let form = Booking(account: "bank", counterparty: "food", amount: "1", date: "2026-12-20")
        let change = try await service.prepare(form.command(in: book))
        _ = try await service.confirmFromNativeView(change)
        do { try await service.confirmCSVFromNativeView(old, target: target); XCTFail() } catch FinanceError.stale {}
        let locked = try await service.previewCSV(value, book: book.bookID, revision: 2)
        do { try await denied.confirmCSVFromNativeView(locked, target: target); XCTFail() } catch FinanceError.stale {}
        service.session.revoke()
        do { try await service.confirmCSVFromNativeView(locked, target: target); XCTFail() } catch FinanceError.locked {}
        XCTAssertTrue(memory.output().isEmpty)
    }
}
#endif
