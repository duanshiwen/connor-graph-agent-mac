#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class EntityDueTests:XCTestCase {
    private let book="00000000-0000-4000-8000-000000000001"
    func testInteroperableDue() throws {
        let env=ProcessInfo.processInfo.environment
        guard let dir=env["CONNOR_DUE_PATH"],let writer=env["CONNOR_DUE_WRITER"] else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ name:String) throws -> [Data] {
            let file=URL(fileURLWithPath:dir).appendingPathComponent(name+".json")
            let frames=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
            return try frames.map { try $0.open(owner:"42",epoch:"1",key:key) }
        }
        let base=try load("base")
        XCTAssertEqual(base.count,8)
        let view=try EntityStream.replay(Array(base.reversed()),book:book)
        let ledger=try EntityLedger(view)
        let id=try XCTUnwrap(ledger.dues.keys.first)
        XCTAssertEqual(ledger.dues[id]?.date,"2024-02-29")
        let tx=try XCTUnwrap(ledger.ledger.transactions.first(where: { p in
            p.entries.contains(where:{ $0.account=="food" && $0.amount==120 })
        }))
        let fields=["rent","2024-02","31","120"]
        XCTAssertThrowsError(try EntityDue.revise(view,fields+["delay","2024-04-01"]))
        let delay=try EntityDue.revise(view,fields+["delay","2024-03-01"])
        let moved=try EntityStream.replay(base+[JSONEncoder().encode(delay)],book:book)
        let feb=try moved.month("2024-02")
        XCTAssertEqual(try ProtectedMonthQuestion.unpaidAmount(feb,page:0),"\n120")
        XCTAssertTrue(try ProtectedMonthQuestion.unpaidAmount(feb,page:1).contains("2024-03-01"))
        XCTAssertThrowsError(try ProtectedMonthQuestion.unpaidAmount(feb,page:2))
        XCTAssertEqual(try ProtectedMonthQuestion.unpaidAmount(moved.month("2024-03"),page:0),"\n0")
        let edit=try EntityDue.revise(view,fields+(writer=="mac" ? ["skip"] : ["paid",tx.id]))
        let raw=try JSONEncoder().encode(edit)
        let updated=try EntityLedger(EntityStream.replay(base+[raw],book:book))
        XCTAssertEqual(updated.dues[id]?.suspended,false)
        XCTAssertEqual(updated.totals.netAssets,380)
        if let file=env["CONNOR_DUE_EXPORT"] {
            let packet=try FinanceRecord.seal(raw,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([packet]).write(to:URL(fileURLWithPath:file),options:.withoutOverwriting)
        } else {
            let others=try ["windows","mac","ios","linux","android","harmony"].flatMap(load)
            let mixed=try EntityStream.replay(others+base,book:book)
            XCTAssertEqual(mixed.conflicts.count,1)
            let pick=try mixed.combine([id:EntityStream.parse(others[0],book:book).op_id],book:book)
            XCTAssertEqual(pick.parents.count,6)
            let done=try EntityStream.replay(others+base+[JSONEncoder().encode(pick)],book:book)
            let settled=try done.month("2024-02")
            XCTAssertEqual(try ProtectedMonthQuestion.unpaidAmount(settled,page:0),"\n0")
            XCTAssertTrue(try ProtectedMonthQuestion.unpaidAmount(settled,page:1).contains(tx.id))
            let result=try EntityLedger(done)
            XCTAssertEqual(result.dues[id]?.fields[4],"paid")
            XCTAssertEqual(result.dues[id]?.suspended,false)
            XCTAssertEqual(result.totals.expense,120)
            XCTAssertEqual(result.totals.netAssets,380)
        }
        print("Accepted shared due")
    }
}
#endif
