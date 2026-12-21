#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class EntityStreamTests: XCTestCase {
    struct Sample: Decodable {
        struct Case: Decodable { let order: [Int]; let amount: String; let conflicts, waiting: Int }
        let book: String
        let operations: [EntityStream.Edit]
        let cases: [Case]
    }
    func testConcurrentResolutionAndMissingDependencies() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        for scenario in sample.cases {
            let input = scenario.order.map { packets[$0] }
            for order in [input, Array(input.reversed())] {
                let result = try EntityStream.replay(order, book: sample.book)
                XCTAssertEqual(result.conflicts.count, scenario.conflicts)
                XCTAssertEqual(result.waiting.count, scenario.waiting)
                XCTAssertEqual(result.values.values.first { $0.kind == "category" }?.value, "餐饮"+scenario.amount)
                let row = try XCTUnwrap(result.values.values.first { $0.kind == "posting" })
                XCTAssertTrue(row.value.contains("[\"food\",\"\(scenario.amount)\"]"))
            }
        }
        var alias = sample.operations[0]
        alias.op_id = financeID()
        let view = try EntityStream.replay([packets[0],JSONEncoder().encode(alias)], book: sample.book)
        XCTAssertEqual(view.aliases.count, 1)
        XCTAssertThrowsError(try EntityStream.replay(packets, book: financeID()))
    }
}
#endif
