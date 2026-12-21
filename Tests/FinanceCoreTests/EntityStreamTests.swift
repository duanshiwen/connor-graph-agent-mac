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

    func testRemoteIdentityMustRemainStable() throws {
        let book = financeID()
        for (kind, fields, next) in [
            ("account", ["bank","asset","银行","open"], ["bank","liability","银行","open"]),
            ("category", ["food","expense","餐饮","open"], ["new","expense","餐饮","open"]),
            ("mapping", ["wallet","bank"], ["new","cash"]),
            ("rule", ["shop","food"], ["new","food"]),
            ("preference", ["CNY","Asia/Shanghai"], ["USD","Asia/Shanghai"])
        ] {
            let id = financeID(), parent = financeID()
            func packet(_ operation: String, _ previous: String, _ value: String) throws -> Data {
                try JSONEncoder().encode(EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: book,
                    op_id: operation, command_id: financeID(), kind: "entity.write", affected_ids: [id],
                    parents: previous.isEmpty ? [] : [previous], dependencies: [],
                    body: .init(changes: [[id,kind,previous,value]])))
            }
            let first = try packet(parent,"",PostingDigests.entityCanonical(JSONEncoder().encode(fields)))
            _ = try EntityStream.replay([first], book: book)
            for value in [try PostingDigests.entityCanonical(JSONEncoder().encode(next)), "legacy"] {
                let altered = try packet(financeID(),parent,value)
                XCTAssertThrowsError(try EntityStream.replay([altered,first], book: book))
            }
        }
    }

    func testIntersectingRevisionsNeedCompleteSelection() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let split = sample.operations[2].body.changes.map { row in
            EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: sample.book, op_id: financeID(),
                command_id: financeID(), kind: "entity.write", affected_ids: [row[0]],
                parents: [row[2]], dependencies: [], body: .init(changes: [row]))
        }
        let data = try (Array(sample.operations.prefix(2)) + split).map { try JSONEncoder().encode($0) }
        let view = try EntityStream.replay(data, book: sample.book)
        XCTAssertThrowsError(try view.combine([split[0].affected_ids[0]:split[0].op_id], book: sample.book))
        let selection = Dictionary(uniqueKeysWithValues: split.map { ($0.affected_ids[0],$0.op_id) })
        let merged = try view.combine(selection, book: sample.book)
        XCTAssertEqual(merged.parents.count, 3)
        let final = try EntityStream.replay([JSONEncoder().encode(merged)] + data, book: sample.book)
        XCTAssertTrue(final.conflicts.isEmpty)
        for row in sample.operations[2].body.changes { XCTAssertEqual(final.values[row[0]]?.value, row[3]) }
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
