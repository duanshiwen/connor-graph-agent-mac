import Foundation
import XCTest
@testable import FinanceCore

final class ReplayTests: XCTestCase {
    private struct Suite: Decodable {
        struct ReplayData: Decodable {
            struct Example: Decodable {
                let name: String
                let ops: [[String?]]
                let expense: String
                let conflicts: [String]
                let representative: String?
            }
            let cases: [Example]
        }
        let replay: ReplayData
    }

    func testReplayOrderAndRetry() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "scenarios-v1", withExtension: "json"))
        let suite = try JSONDecoder().decode(Suite.self, from: Data(contentsOf: url))
        XCTAssertEqual(suite.replay.cases.count, 7)
        for example in suite.replay.cases {
            let operations = try example.ops.map { row -> Replay.Operation in
                guard row.count == 6 else { throw FinanceError.invalid }
                return try Replay.Operation(opId: XCTUnwrap(row[0]), txId: XCTUnwrap(row[1]),
                                            parents: [row[2]].compactMap { $0 }, commandId: XCTUnwrap(row[3]),
                                            digest: row[5] ?? "reverse", strongKey: row[4], reversed: row[5] == nil)
            }
            let expected = try Replay.resolve(operations)
            let amounts = Dictionary(uniqueKeysWithValues: operations.map { ($0.opId, $0.digest) })
            let reverse = Array(operations.reversed())
            for delivery in [operations, reverse, operations + reverse] {
                let projection = try Replay.resolve(delivery)
                XCTAssertEqual(projection, expected, example.name)
                XCTAssertEqual(projection.conflicts, example.conflicts, example.name)
                if let first = example.representative {
                    XCTAssertEqual(projection.active, [first])
                    XCTAssertEqual(Set(projection.aliases.values), [first])
                }
                let sum = try projection.active.reduce(Int64.zero) { acc, id in
                    try acc + XCTUnwrap(amounts[id].flatMap(Int64.init))
                }
                XCTAssertEqual(sum, Int64(example.expense), example.name)
            }
        }
    }

    func testGraphValidityAndResolution() throws {
        func op(_ id: String, _ parents: [String]) -> Replay.Operation {
            Replay.Operation(opId: id, txId: "t", parents: parents, commandId: "c" + id,
                             digest: id, strongKey: nil, reversed: false)
        }
        let root = op("a", []), b = op("b", ["a"]), c = op("c", ["a"])
        XCTAssertThrowsError(try Replay.resolve([b]))
        XCTAssertThrowsError(try Replay.resolve([root, op("a", ["b"])]))
        XCTAssertThrowsError(try Replay.resolve([op("a", ["b"]), b]))
        let d = op("d", ["b", "c"])
        XCTAssertEqual(try Replay.resolve([d, root, c, b]).active, ["d"])
        let e = op("e", ["c", "b"])
        let fork = try Replay.resolve([d, e, root, c, b])
        XCTAssertTrue(fork.active.isEmpty)
        XCTAssertEqual(fork.conflicts, ["d", "e"])
    }
}
