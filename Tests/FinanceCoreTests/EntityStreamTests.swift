#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class EntityStreamTests: XCTestCase {
    struct Sample: Decodable {
        struct Case: Decodable { let order: [Int]; let amount: String; let conflicts, waiting: Int }
        let book: String
        let operations: [EntityStream.Edit]
        let cases: [Case]
    }
    func testEntityEnvelopeExchange() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let key = SymmetricKey(data: Data(repeating: 7, count: 32))
        let local = try sample.operations.map {
            try FinanceRecord.seal(JSONEncoder().encode($0), owner: "42", epoch: "1", version: "1", key: key)
        }
        var groups = [local]
        let env = ProcessInfo.processInfo.environment
        if let path = env["CONNOR_ENTITY_EXPORT"] {
            try JSONEncoder().encode(local).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        if let path = env["CONNOR_ENTITY_INTEROP"] {
            for name in ["mac","ios","android","harmony","linux","windows"] {
                let file = URL(fileURLWithPath: path).appendingPathComponent(name+".json")
                groups.append(try JSONDecoder().decode([FinanceRecord].self, from: Data(contentsOf: file)))
            }
        }
        var mixed = [Data]()
        for group in groups {
            let packets = try group.map { try $0.open(owner: "42", epoch: "1", key: key) }
            guard packets.count == 7 else { throw FinanceError.invalid }
            mixed += packets
            for scenario in sample.cases {
                let result = try EntityStream.replay(scenario.order.reversed().map { packets[$0] }, book: sample.book)
                XCTAssertEqual(result.conflicts.count, scenario.conflicts)
                XCTAssertEqual(result.waiting.count, scenario.waiting)
                XCTAssertEqual(result.values.values.first { $0.kind == "category" }?.value, "餐饮"+scenario.amount)
            }
        }
        let result = try EntityStream.replay(Array(mixed.reversed()), book: sample.book)
        XCTAssertEqual(result.values.values.first { $0.kind == "category" }?.value, "餐饮115")
        if groups.count == 7 { print("Accepted six entity streams") }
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
