import CryptoKit
import XCTest
@testable import FinanceCore

final class ReceiptExchangeTests:XCTestCase,@unchecked Sendable {
    private let seed=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"],
                             bookID:"00000000-0000-4000-8000-000000000001")
    private let code=Data(repeating:28,count:32).base64EncodedString()
    private let pass=Data(repeating:27,count:32).base64EncodedString()
    private func read(_ folder:String,_ name:String) throws -> Data {
        try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name))
    }

    func testSeparateOriginalAndWritableReceipt() async throws {
        let env=ProcessInfo.processInfo.environment
        guard env["CONNOR_RECEIPT_OUTPUT"] != nil || env["CONNOR_RECEIPT_PATH"] != nil else { return }
        let receipt=try read(XCTUnwrap(env["CONNOR_PROOF_PATH"]),"receipt.txt")
        let writer=try XCTUnwrap(env["CONNOR_PROOF_WRITER"])
        let folder=try XCTUnwrap(env["CONNOR_CONTINUATION_PATH"])
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:root) }
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:financeID(),epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let master=SymmetricKey(size:.bits256)
        let sender=FinanceService(isolated:seed,file:root.appendingPathComponent("journal"),session:session,
                                  sourceKey:SymmetricKey(size:.bits256),testKey:master)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        func export(_ data:Data) async throws -> Data {
            let add=try await sender.prepareOriginal(data)
            try await sender.confirmOriginal(add.id)
            let token=try await sender.beginOriginalExport(add.id)
            let archived=try await sender.confirmOriginalExport(token.id,reentered:token.material)
            return try BackupContainer.seal(BackupContainer.open(archived,material:token.material),material:code)
        }
        let wrong=try await export(Data("wrong receipt".utf8))
        let own=try await export(receipt)
        let names=env["CONNOR_RECEIPT_OUTPUT"]==nil ? ["windows","android","linux","harmony","mac","ios"] : [writer]
        for name in names {
            let graph=try read(folder,name+".bin")
            let file=try env["CONNOR_RECEIPT_PATH"].map { try read($0,name+".bin") } ?? own
            let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
            let archived=try codec.readFrozen(graph,material:pass)
            let ledger=try EntityLedger(archived.history.audit(seed).projection(seed))
            let proof=try XCTUnwrap(ledger.proofs.keys.first)
            let path=root.appendingPathComponent(name)
            let lab=try WritableBranches(session:session,root:path,master:master,book:seed.bookID)
            let stage=try await lab.prepareGraphs([graph],material:pass,template:seed,includeFrozen:true)
            try await lab.confirm(stage.token)
            let account=try await lab.current()
            do { _=try await account.prepareProofOriginal(wrong,material:code,proof:proof);XCTFail() } catch {}
            do { _=try await account.prepareProofOriginal(file,material:pass,proof:proof);XCTFail() } catch {}
            let cancelled=try await account.prepareProofOriginal(file,material:code,proof:proof)
            await account.cancelOriginal(cancelled.id)
            do { try await account.confirmProofOriginal(cancelled.id);XCTFail() } catch {}
            let empty=try await account.originalIDs()
            XCTAssertTrue(empty.isEmpty)
            let preview=try await account.prepareProofOriginal(file,material:code,proof:proof)
            do { try await account.confirmOriginal(preview.id);XCTFail() } catch {}
            try await account.confirmProofOriginal(preview.id)
            do { try await account.confirmProofOriginal(preview.id);XCTFail() } catch {}
            try await lab.verifyLocalProof(proof,document:preview.id)
            let actual=try await account.readOriginal(preview.id)
            XCTAssertEqual(actual,receipt)
            try await lab.close()
            let again=try WritableBranches(session:session,root:path,master:master,book:seed.bookID)
            try await again.verifyLocalProof(proof,document:preview.id)
            let old=try await again.localMonths("2024-02")
            func spend(_ minor:String) async throws {
                let draft=try await again.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:minor))
                try await again.confirmLocal(draft.token)
            }
            try await spend("8")
            let source=try await again.current()
            let draft=try await source.beginLocalBackup(includingOriginals:true)
            let joint=try await source.confirmLocalBackup(id:draft.id,reentered:draft.material)
            var damaged=joint
            damaged[damaged.count-1] ^= 1
            do { _=try await again.prepare(damaged,material:draft.material);XCTFail() } catch {}
            do { _=try await again.prepare(joint,material:pass);XCTFail() } catch {}
            func verify(_ count:Int,_ balance:Int64) async throws {
                try await again.verifyLocalProof(proof,document:preview.id)
                let reports=try await again.localMonths("2024-02")
                XCTAssertEqual(reports,old)
                let bytes=try await again.exportGraphs(material:pass,includeFrozen:true)
                let copy=try codec.readFrozen(bytes,material:pass)
                XCTAssertEqual(copy.history.rows.count,count)
                XCTAssertEqual(copy.receipts,archived.receipts)
                XCTAssertEqual(copy.packets,archived.packets)
                XCTAssertEqual(copy.history.imports,archived.history.imports)
                let audit=try copy.history.audit(seed)
                XCTAssertEqual(try EntityLedger(audit.projection(seed)).totals.knownAssets,balance)
            }
            try await verify(139,337)
            let second=try await again.prepare(joint,material:draft.material)
            try await again.confirm(second.token)
            do { _=try await source.readOriginal(preview.id);XCTFail() } catch {}
            try await spend("9")
            try await verify(140,328)
            let back=try await again.prepareRollback(material:pass)
            try await again.confirm(back.token)
            try await verify(139,337)
            let forward=try await again.prepareRollback(material:draft.material)
            try await again.confirm(forward.token)
            try await verify(140,328)
            try await again.close()
        }
        if let out=env["CONNOR_RECEIPT_OUTPUT"] { try own.write(to:URL(fileURLWithPath:out),options:.withoutOverwriting) }
        print("Accepted original and matching restored proof")
    }
}
