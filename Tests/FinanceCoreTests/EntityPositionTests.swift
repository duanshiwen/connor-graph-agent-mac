#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class EntityPositionTests:XCTestCase {
    func testSharedPosition() throws {
        let env=ProcessInfo.processInfo.environment
        guard let dir=env["CONNOR_POSITION_PATH"],let writer=env["CONNOR_POSITION_WRITER"] else { return }
        let book="00000000-0000-4000-8000-000000000001"
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ name:String) throws -> [Data] {
            let file=URL(fileURLWithPath:dir).appendingPathComponent(name+".json")
            let frames=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
            return try frames.map { try $0.open(owner:"42",epoch:"1",key:key) }
        }
        let base=try load("base")
        XCTAssertEqual(base.count,4)
        let view=try EntityStream.replay(Array(base.reversed()),book:book)
        let initial=try XCTUnwrap(EntityLedger(view).positions.values.first)
        XCTAssertEqual(initial.value.units,6)
        XCTAssertEqual(initial.value.cost,6120)
        XCTAssertEqual(initial.value.realized,620)
        XCTAssertEqual(initial.value.dividends,300)
        XCTAssertNil(initial.value.market)
        func append(_ kind:String,_ units:String,_ amount:String) throws -> EntityStream.Edit {
            try EntityPosition.append(view,account:"bank",instrument:"fund",scale:"0",event:["2024-02-29",kind,units,amount,"0","manual"])
        }
        XCTAssertThrowsError(try append("sell","7","9999"))
        let edit=try append("quote","0",writer=="mac" ? "1240" : "1250")
        let raw=try JSONEncoder().encode(edit)
        let result=try EntityLedger(EntityStream.replay([raw]+base,book:book))
        XCTAssertEqual(result.positions.values.first?.value.market,writer=="mac" ? 7440 : 7500)
        XCTAssertEqual(result.totals.netAssets,0)
        if let file=env["CONNOR_POSITION_EXPORT"] {
            let packet=try FinanceRecord.seal(raw,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([packet]).write(to:URL(fileURLWithPath:file),options:.withoutOverwriting)
        } else {
            let peers=try ["windows","mac","ios","linux","android","harmony"].flatMap(load)
            let mixed=try EntityStream.replay(peers+base,book:book)
            let first=try EntityStream.parse(peers[0],book:book)
            let pick=try mixed.combine([first.affected_ids[0]:first.op_id],book:book)
            XCTAssertEqual(pick.parents.count,6)
            let done=try EntityLedger(EntityStream.replay(peers+base+[JSONEncoder().encode(pick)],book:book))
            XCTAssertEqual(done.positions.values.first?.value.market,7200)
            XCTAssertEqual(done.positions.values.first?.value.unrealized,1080)
            XCTAssertEqual(done.totals.netAssets,0)
        }
        print("Accepted investment positions")
    }
}
#endif
