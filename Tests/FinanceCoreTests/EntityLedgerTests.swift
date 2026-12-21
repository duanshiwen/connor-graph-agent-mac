#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class EntityLedgerTests: XCTestCase {
    func testCrossDeviceSourceResolutionUsesEntireCandidateSet() throws {
        struct Sample: Decodable { let book, source: String; let operations: [EntityStream.Edit]; let totals: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-source-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        let row = sample.operations.last!.body.changes[0]
        let members = try SourceRevision(row[3], id: row[0]).members
        func review(_ n: Int) throws -> ImportSourceReview {
            let group = try ImportSourceReview.resolve(sample.source, members: Array(members.prefix(n)))
            return .init(groups: [group], total: 0)
        }
        let groups = try exchange(sample.operations, book: sample.book, code: 9, family: "SOURCE")
        for i in packets.indices {
            let sets = groups.map { Array($0.prefix(i+1)) }
            for subset in sets + [sets.flatMap { $0 }] {
                let stream = try EntityStream.replay(Array(subset.reversed()) + subset, book: sample.book)
                XCTAssertEqual(String(try review(i == 4 ? 3 : 2).reviewedTotal(stream)), sample.totals[i])
                XCTAssertEqual(try review(i == 4 ? 2 : 3).reviewedTotal(stream), 0)
            }
        }
        if groups.count == 6 { print("Accepted six source streams") }
        XCTAssertThrowsError(try SourceRevision(row[3].replacingOccurrences(of: "102", with: "001"), id: row[0]))
    }

    private func exchange(_ edits: [EntityStream.Edit], book: String, code: UInt8, family: String) throws -> [[Data]] {
        let key = SymmetricKey(data: Data(repeating: code, count: 32))
        let local = try edits.map {
            try FinanceRecord.seal(JSONEncoder().encode($0), owner: "42", epoch: "1", version: "1", key: key)
        }
        let env = ProcessInfo.processInfo.environment
        if let path = env["CONNOR_\(family)_EXPORT"] {
            try JSONEncoder().encode(local).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
        var groups = [[Data]]()
        for name in ["mac","ios","android","harmony","linux","windows"] {
            let packets: [FinanceRecord]
            if let dir = env["CONNOR_\(family)_INTEROP"] {
                let file = URL(fileURLWithPath: dir).appendingPathComponent(name+".json")
                packets = try JSONDecoder().decode([FinanceRecord].self, from: Data(contentsOf: file))
            } else { packets = local }
            let opened = try packets.map { try $0.open(owner: "42", epoch: "1", key: key) }
            guard opened.count == edits.count else { throw FinanceError.invalid }
            for i in opened.indices {
                XCTAssertEqual(try EntityStream.parse(opened[i], book: book), edits[i])
            }
            groups.append(opened)
            if env["CONNOR_\(family)_INTEROP"] == nil { break }
        }
        return groups
    }

    func testRefundExchange() throws {
        struct Sample: Decodable { let book: String; let operations: [EntityStream.Edit]; let expense: [String?] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-refund-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let groups = try exchange(sample.operations, book: sample.book, code: 8, family: "REFUND")
        for i in sample.operations.indices {
            let sets = groups.map { Array($0.prefix(i+1)) }
            for set in sets + [sets.flatMap { $0 }] {
                let view = try EntityStream.replay(Array(set.reversed()) + set, book: sample.book)
                if i == 6 { XCTAssertEqual(view.conflicts.count, 1); continue }
                let result = try EntityLedger(view, isolatedSubtotal: true)
                XCTAssertEqual(String(result.totals.expense), sample.expense[i])
                XCTAssertEqual(result.excluded.values.sorted(), i == 3 ? [80,150] : [])
            }
        }
        if groups.count == 6 { print("Accepted six refund streams") }
    }

    func testRejectFalseOriginalAndRebindingAfterVoid() throws {
        struct Sample: Decodable { let book: String; let operations: [EntityStream.Edit] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-refund-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let ops = sample.operations
        let packets = try ops.map { try JSONEncoder().encode($0) }
        func modified(_ index: Int, parent: String?, dependencies: [String]) throws -> Data {
            let edit = ops[index]
            var rows = edit.body.changes
            if let parent {
                rows[0][2] = parent
                rows[0][3] = ops[1].body.changes.last![3]
            }
            return try JSONEncoder().encode(EntityStream.Edit(schema_version: "1", rules_version: "1",
                book_id: sample.book, op_id: edit.op_id, command_id: edit.command_id, kind: edit.kind,
                affected_ids: edit.affected_ids, parents: parent.map { [$0] } ?? [], dependencies: dependencies,
                body: .init(changes: rows)))
        }
        let wrong = try modified(2, parent: nil, dependencies: [ops[0].op_id])
        XCTAssertThrowsError(try EntityStream.replay(Array(packets.prefix(2)) + [wrong], book: sample.book))
        let changed = try modified(6, parent: ops[5].op_id, dependencies: [])
        XCTAssertThrowsError(try EntityStream.replay(Array(packets.prefix(6)) + [changed], book: sample.book))
    }

    func testManualCorrectionRequiresCurrentRefund() throws {
        struct Sample: Decodable { let book: String; let operations: [EntityStream.Edit] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-refund-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.prefix(4).map { try JSONEncoder().encode($0) }
        let view = try EntityStream.replay(packets, book: sample.book)
        let id = sample.operations[3].affected_ids[0]
        let parent = sample.operations[3].op_id
        for (input, expected) in [("0",420),("100",320),("120",300),("145",500)] {
            let edit = try EntityLedger.correct(view, book: sample.book, id: id, parent: parent, minor: input)
            let after = try EntityStream.replay(packets + [JSONEncoder().encode(edit)], book: sample.book)
            let totals = try EntityLedger(after, isolatedSubtotal: true)
            XCTAssertEqual(totals.totals.expense, Int64(expected))
            XCTAssertEqual(totals.excluded.count, input == "145" ? 2 : 0)
            let journal = Journal(currency:.CNY,timezone:"Asia/Shanghai", accounts:["bank":.asset,"food":.expense],liquid:["bank"],bookID:sample.book)
            let entries = packets.map { FrozenEntityEvidence.Audit.Input(record:financeID(),body:$0) }
            var audit = FrozenEntityEvidence.Audit(inputs:entries,reviewed:nil,localChanges:[try JSONEncoder().encode(edit)])
            let restored = try audit.projection(journal)
            XCTAssertEqual(try EntityLedger(restored, isolatedSubtotal:true).excluded,totals.excluded)
            if input == "145" {
                let fix = try EntityLedger.correct(restored,book:sample.book,id:id,parent:edit.op_id,minor:"120")
                audit.localChanges?.append(try JSONEncoder().encode(fix))
                XCTAssertEqual(try EntityLedger(audit.projection(journal)).totals.expense,300)
            }
        }
        XCTAssertThrowsError(try EntityLedger.correct(view, book: sample.book, id: id, parent: financeID(), minor: "100"))
        XCTAssertThrowsError(try EntityLedger.correct(view, book: sample.book, id: id, parent: parent, minor: "151"))
    }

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
