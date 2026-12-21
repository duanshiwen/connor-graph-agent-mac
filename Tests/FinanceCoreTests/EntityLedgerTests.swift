#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class EntityLedgerTests: XCTestCase {
    func testConcurrentRefundAndVoid() throws {
        struct Sample: Decodable { let book: String; let operations: [EntityStream.Edit]; let expense: [String?] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-refund-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        for i in packets.indices {
            let rows = Array(packets.prefix(i+1))
            for input in [rows, Array(rows.reversed()), rows + Array(rows.reversed())] {
                let view = try EntityStream.replay(input, book: sample.book)
                if i == 6 {
                    XCTAssertEqual(view.conflicts.count, 1)
                    XCTAssertThrowsError(try EntityLedger(view, isolatedSubtotal: true))
                    continue
                }
                let result = try EntityLedger(view, isolatedSubtotal: true)
                XCTAssertEqual(String(result.totals.expense), sample.expense[i])
                if i == 3 {
                    XCTAssertEqual(result.excluded.values.sorted(), [80,150])
                    XCTAssertThrowsError(try EntityLedger(view))
                } else { XCTAssertTrue(result.excluded.isEmpty) }
            }
        }
    }

    func testResolvedProjection() throws {
        struct Sample: Decodable { let book: String; let operations: [EntityStream.Edit] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-ledger-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        XCTAssertThrowsError(try EntityLedger(EntityStream.replay(Array(packets.prefix(4)), book: sample.book)))
        XCTAssertThrowsError(try EntityLedger(EntityStream.replay(Array(packets.dropFirst()), book: sample.book)))
        var view = try EntityStream.replay(Array(packets.reversed()) + packets, book: sample.book)
        let result = try EntityLedger(view)
        XCTAssertEqual(result.totals.income, 10000)
        XCTAssertEqual(result.totals.expense, 515)
        XCTAssertEqual(result.totals.netAssets, 9485)
        XCTAssertEqual(result.totals.balances["bank"], 9785)
        XCTAssertEqual(result.totals.balances["card"], -300)
        XCTAssertEqual(result.rules["食堂"], "food")
        XCTAssertEqual(result.mappings["wallet01"], "bank")
        let item = try XCTUnwrap(view.values.first { $0.value.kind == "mapping" })
        view.values[item.key] = .init(kind: "mapping", value: #"["wallet01","food"]"#, operation: item.value.operation)
        XCTAssertThrowsError(try EntityLedger(view))
    }
}
#endif
