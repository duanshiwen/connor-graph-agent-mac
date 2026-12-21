import CryptoKit
import XCTest
@testable import FinanceCore

final class ContinuationExchangeTests:XCTestCase,@unchecked Sendable {
    private let writers=["windows","android","linux","harmony","mac","ios"]
    private let env=ProcessInfo.processInfo.environment
    private let seed=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],
                             liquid:["bank"],bookID:"00000000-0000-4000-8000-000000000001")
    private var codec:EntityArchive { EntityArchive(owner:"42",epoch:"1",book:seed.bookID) }
    private func key(_ byte:UInt8)->String { Data(repeating:byte,count:32).base64EncodedString() }
    private func load(_ name:String,_ file:String) throws -> Data {
        let path=try XCTUnwrap(env["CONNOR_"+name])
        return try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent(file))
    }
    private func packets(_ name:String) throws -> [FinanceRecord] {
        try JSONDecoder().decode([FinanceRecord].self,from:load("COMBINED_OPS",name+".json"))
    }

    private func create(_ author:String) throws -> Data {
        let copies=try writers.map { try load("COMBINED_PATH",$0+".bin") }
        var graph=try codec.reconcileHistory(copies,material:key(26))
        let deviceKey=SymmetricKey(data:Data(repeating:10,count:32))
        for record in try packets("windows") {
            let selected=try EntityStream.parse(record.open(owner:"42",epoch:"1",key:deviceKey),book:seed.bookID)
            let view=try EntityStream.replay(graph.rows,book:seed.bookID)
            let decision=try view.combine([selected.affected_ids[0]:selected.op_id],book:seed.bookID)
            graph.rows.append(try JSONEncoder().encode(decision))
        }
        XCTAssertEqual(graph.rows.count,118)
        let cuts=try codec.read(load("CUTS_PATH","base.bin"),material:key(24))
        let votes=try writers.map { try load("SOURCEVOTE_PATH",$0+".bin") }
        let preferred=try codec.read(votes[0],material:key(25)).rows.map { try EntityStream.parse($0,book:seed.bookID) }
        let choice=try XCTUnwrap(preferred.first { $0.kind=="entity.resolve" })
        var merged=try codec.reconcileHistory(votes+[codec.seal(cuts,material:key(25)),codec.seal(graph,material:key(25))],material:key(25))
        XCTAssertEqual(merged.rows.count,137)
        let state=try merged.audit(seed).projection(seed)
        let pick=try state.combine([choice.affected_ids[0]:choice.op_id],book:seed.bookID)
        merged.rows.append(try JSONEncoder().encode(pick))
        merged.cuts["2024-02",default:[]].append(try merged.rows.map { try EntityStream.parse($0,book:seed.bookID).op_id }.sorted())
        XCTAssertEqual(try merged.audit(seed).reviewed,100)
        let pending=try packets(author)
        let device="00000000-0000-4000-8000-000000000099"
        let marks=[FrozenEntityEvidence.Receipt(device:device,record:pending[1].recordId,cursor:31,verified:false),
                   FrozenEntityEvidence.Receipt(device:device,record:pending[2].recordId,cursor:32,verified:true)]
        return try codec.sealFrozen(.init(history:merged,packets:pending,receipts:marks),material:key(27))
    }

    private func verify(_ bytes:Data,_ name:String) async throws {
        let archive=try codec.readFrozen(bytes,material:key(27))
        XCTAssertEqual(archive.history.rows.count,138)
        XCTAssertEqual(archive.history.imports.count,4)
        XCTAssertEqual(archive.packets,try packets(name).sorted { $0.recordId<$1.recordId })
        XCTAssertEqual(try archive.history.audit(seed).reviewed,100)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:root) }
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:financeID(),epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let master=SymmetricKey(size:.bits256)
        let lab=try WritableBranches(session:session,root:root,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([bytes],material:key(27),template:seed,includeFrozen:true)
        XCTAssertEqual(stage.summary.frozenCount,7)
        XCTAssertEqual(stage.summary.frozenVerified,1)
        XCTAssertEqual(stage.summary.frozenAwaiting,1)
        try await lab.confirm(stage.token)
        let old=try await lab.localMonths("2024-02")
        XCTAssertEqual(old.map { $0.totals.knownAssets },[440,380,345])
        XCTAssertEqual(old.last?.totals.debt,800)
        let edit=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"8"))
        try await lab.confirmLocal(edit.token)
        try await lab.close()
        let reopened=try WritableBranches(session:session,root:root,master:master,book:seed.bookID)
        let current=try await reopened.localMonths("2024-02")
        XCTAssertEqual(old,current)
        let recovery=BackupContainer.newRecoveryMaterial()
        let saved=try await reopened.exportGraphs(material:recovery,includeFrozen:true)
        let renewed=try codec.readFrozen(saved,material:recovery)
        XCTAssertEqual(renewed.history.rows.count,139)
        XCTAssertEqual(renewed.packets,archive.packets)
        XCTAssertEqual(renewed.receipts,archive.receipts)
        XCTAssertEqual(renewed.history.imports,archive.history.imports)
        let checked=try renewed.history.audit(seed)
        XCTAssertEqual(checked.reviewed,100)
        XCTAssertEqual(try EntityLedger(checked.projection(seed)).totals.knownAssets,337)
        try await reopened.close()
    }

    func testContinuation() async throws {
        if let output=env["CONNOR_CONTINUATION_OUTPUT"] {
            let writer=try XCTUnwrap(env["CONNOR_PROOF_WRITER"])
            let bytes=try create(writer)
            try await verify(bytes,writer)
            try bytes.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        } else if env["CONNOR_CONTINUATION_PATH"] != nil {
            for name in writers { try await verify(load("CONTINUATION_PATH",name+".bin"),name) }
        } else { return }
        print("Accepted writable history and frozen receipts")
    }
}
