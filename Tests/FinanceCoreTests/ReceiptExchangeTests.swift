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

    private let resumed=Data(repeating:29,count:32).base64EncodedString()
    private func settle(_ lab:WritableBranches,codec:EntityArchive) async throws -> Data {
        for correcting in [false,true] {
            let parts=["2024-03","2024-03-01","bank","loan",correcting ? "310":"300","interest",correcting ? "18":"20","fees",correcting ? "2":"5"]
            let draft=try await lab.prepareLocalRepayment(parts,correcting:correcting)
            try await lab.confirmLocal(draft.token)
            let cut=try await lab.prepareLocalMonth("2024-03")
            try await lab.confirmLocal(cut.token)
        }
        let months=try await lab.localMonths("2024-03")
        XCTAssertEqual(months.map{$0.totals.debt},[500,490])
        XCTAssertEqual(months.map{$0.totals.knownAssets},[303,308])
        XCTAssertEqual(months.last?.totals.balances["bank"],748)
        let bytes=try await lab.exportGraphs(material:resumed,includeFrozen:true)
        let decoded=try codec.readFrozen(bytes,material:resumed)
        XCTAssertEqual(decoded.history.rows.count,152)
        return bytes
    }

    func testThreeFrozenCopiesRemainIndependentlyWritable() async throws {
        guard let folder=ProcessInfo.processInfo.environment["CONNOR_RESUMED_PATH"] else { return }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:root) }
        let master=SymmetricKey(size:.bits256)
        let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:financeID(),epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let lab=try WritableBranches(session:session,root:root,master:master,book:seed.bookID)
        var ids=[String]()
        for name in ["windows","android","linux"] {
            let bytes=try read(folder,name+".bin")
            let draft=try await lab.prepareGraphs([bytes],material:resumed,template:seed,includeFrozen:true)
            try await lab.confirm(draft.token)
            ids.append(draft.destination)
            if name != "linux" {
                let entry=EntityEntry(kind:.expense,date:"2024-03-02",funding:"bank",other:"food",minor:name=="windows" ? "8":"9")
                let edit=try await lab.prepareLocal(entry)
                try await lab.confirmLocal(edit.token)
            }
        }
        try await lab.close()
        let reopened=try WritableBranches(session:session,root:root,master:master,book:seed.bookID)
        let history=try await reopened.historyIDs()
        XCTAssertEqual(history,[ids[1],ids[0]])
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        for (destination,expected) in [(ids[0],300),(nil as String?,308),(ids[1],299)] {
            let preview=try await reopened.prepareRollback(material:resumed,destination:destination)
            XCTAssertTrue(preview.projectionDetail.contains("当前分支"))
            XCTAssertTrue(preview.projectionDetail.components(separatedBy:"目标分支").last?.contains("净资产 \(expected)") == true)
            try await reopened.confirm(preview.token)
            let bytes=try await reopened.exportGraphs(material:pass,includeFrozen:true)
            let data=try codec.readFrozen(bytes,material:pass)
            let value=try EntityLedger(data.history.audit(seed).projection(seed)).totals
            XCTAssertEqual(value.knownAssets,Int64(expected))
            let trail=try await reopened.auditPage("",16)
            XCTAssertTrue(trail.contains(expected==308 ? "共 152 条":"共 153 条"))
            let reports=try await reopened.localMonths("2024-03")
            XCTAssertEqual(reports.map{$0.totals.debt},[500,490])
            if expected == 308 {
                let entry=EntityEntry(kind:.expense,date:"2024-03-02",funding:"bank",other:"food=30,fees=8",minor:"38")
                let split=try await reopened.prepareLocal(entry)
                try await reopened.confirmLocal(split.token)
                let changed=try await reopened.exportGraphs(material:pass,includeFrozen:true)
                let copy=try codec.readFrozen(changed,material:pass)
                let ledger=try EntityLedger(copy.history.audit(seed).projection(seed))
                XCTAssertEqual(ledger.totals.knownAssets,270)
                let row=try XCTUnwrap(ledger.ledger.transactions.first(where: {$0.business_date=="2024-03-02" && $0.entries.count==3}))
                XCTAssertThrowsError(try EntityEntry(kind:.amend,minor:"40",original:row.id).edit(copy.history.audit(seed).projection(seed),journal:seed))
                for (parts,total) in [("food=29,fees=9","38"),("food=31,fees=9","40")] {
                    let update=try await reopened.prepareLocal(EntityEntry(kind:.amend,other:parts,minor:total,original:row.id))
                    try await reopened.confirmLocal(update.token)
                }
                let revised=try await reopened.exportGraphs(material:pass,includeFrozen:true)
                let updated=try codec.readFrozen(revised,material:pass).history.audit(seed).projection(seed)
                let after=try EntityLedger(updated)
                XCTAssertEqual(after.totals.knownAssets,268)
                XCTAssertEqual(after.totals.balances["bank"],708)
                for other in ["fees=9,food=31","food=40","food=31,food=9","bank=31,fees=9"] {
                    XCTAssertThrowsError(try EntityEntry(kind:.amend,other:other,minor:"40",original:row.id).edit(updated,journal:seed))
                }
                for (category,amount) in [("food","12"),("fees","9")] {
                    let refund=EntityEntry(kind:.refund,date:"2024-04-01",funding:"bank",other:category,minor:amount,original:row.id)
                    let preview=try await reopened.prepareLocal(refund)
                    try await reopened.confirmLocal(preview.token)
                }
                let bytesAfterRefund=try await reopened.exportGraphs(material:pass,includeFrozen:true)
                let audit=try codec.readFrozen(bytesAfterRefund,material:pass).history.audit(seed)
                let paid=try audit.projection(seed)
                let settled=try EntityLedger(paid)
                XCTAssertEqual(settled.totals.knownAssets,289)
                XCTAssertEqual(settled.totals.balances["bank"],729)
                XCTAssertThrowsError(try EntityEntry(kind:.amend,other:"food=30,fees=10",minor:"40",original:row.id).edit(paid,journal:seed))
                let extra=try EntityEntry(kind:.refund,date:"2024-04-02",funding:"bank",other:"fees",minor:"1",original:row.id).edit(paid,journal:seed)
                var rows=try audit.inputs.compactMap { input -> Data? in
                    let raw=try JSONSerialization.jsonObject(with:input.body) as? [String:Any]
                    return (raw?["kind"] as? String)?.hasPrefix("entity.") == true ? input.body : nil
                }
                rows.append(contentsOf:audit.localChanges ?? [])
                rows.append(try JSONEncoder().encode(extra))
                let blocked=try EntityStream.replay(rows,book:seed.bookID)
                XCTAssertThrowsError(try EntityLedger(blocked))
                let review=try EntityLedger(blocked,isolatedSubtotal:true)
                XCTAssertEqual(review.excluded.count,3)
                XCTAssertEqual(review.totals.knownAssets,268)
                XCTAssertEqual(review.totals.balances["bank"],708)
                let fix=try EntityLedger.correct(blocked,book:seed.bookID,id:extra.affected_ids[0],parent:extra.op_id,minor:"0")
                rows.append(try JSONEncoder().encode(fix))
                XCTAssertEqual(try EntityLedger(EntityStream.replay(rows,book:seed.bookID)).totals.knownAssets,289)
                for refund in settled.ledger.transactions where refund.original_tx_id == row.id {
                    let reverse=try await reopened.prepareLocal(EntityEntry(kind:.void,original:refund.id))
                    try await reopened.confirmLocal(reverse.token)
                }
                let undo=try await reopened.prepareLocal(EntityEntry(kind:.void,original:row.id))
                try await reopened.confirmLocal(undo.token)
                let cleared=try await reopened.exportGraphs(material:pass,includeFrozen:true)
                let final=try EntityLedger(codec.readFrozen(cleared,material:pass).history.audit(seed).projection(seed))
                XCTAssertEqual(final.totals.knownAssets,308)
                XCTAssertEqual(final.totals.balances["bank"],748)
            }
        }
        try await reopened.close()
        print("Accepted three independent writable frozen branches")
    }

    func testReadResumed() async throws {
        guard let folder=ProcessInfo.processInfo.environment["CONNOR_RESUMED_PATH"] else { return }
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:root) }
        for name in ["mac","ios","windows","android","harmony","linux"] {
            let file=try read(folder,name+".bin")
            let input=try codec.readFrozen(file,material:resumed)
            XCTAssertEqual(input.history.rows.count,152)
            let scope=FinanceSession.Scope(owner:"42",device:financeID(),session:financeID(),epoch:"1",generation:1)
            let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
            let lab=try WritableBranches(session:session,root:root.appendingPathComponent(name),master:SymmetricKey(size:.bits256),book:seed.bookID)
            let draft=try await lab.prepareGraphs([file],material:resumed,template:seed,includeFrozen:true)
            try await lab.confirm(draft.token)
            let feb=try await lab.localMonths("2024-02")
            let mar=try await lab.localMonths("2024-03")
            XCTAssertEqual(feb.count,7)
            XCTAssertEqual(feb.last?.totals.debt,800)
            XCTAssertEqual(feb.last?.receivable,Decimal(30000))
            XCTAssertEqual(mar.map{$0.totals.debt},[500,490])
            XCTAssertEqual(mar.last?.totals.balances["bank"],748)
            XCTAssertEqual(mar.last?.totals.knownAssets,308)
            let edit=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-03-02",funding:"bank",other:"food",minor:"8"))
            try await lab.confirmLocal(edit.token)
            let output=try await lab.exportGraphs(material:pass,includeFrozen:true)
            let copy=try codec.readFrozen(output,material:pass)
            XCTAssertEqual(copy.history.rows.count,153)
            XCTAssertEqual(copy.history.imports,input.history.imports)
            XCTAssertEqual(copy.receipts,input.receipts)
            XCTAssertEqual(copy.packets,input.packets)
            let totals=try EntityLedger(copy.history.audit(seed).projection(seed)).totals
            XCTAssertEqual(totals.balances["bank"],740)
            XCTAssertEqual(totals.knownAssets,300)
            let oldFeb=try await lab.localMonths("2024-02")
            let oldMar=try await lab.localMonths("2024-03")
            XCTAssertEqual(feb,oldFeb)
            XCTAssertEqual(mar,oldMar)
            try await lab.close()
        }
        print("Accepted six resumed ledgers with nine historical reports")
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
        let names=env["CONNOR_RECEIPT_OUTPUT"]==nil && env["CONNOR_RESUMED_OUTPUT"]==nil ? ["windows","android","linux","harmony","mac","ios"] : [writer]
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
            if let directory=env["CONNOR_RECEIPT_PATH"] {
                for source in names {
                    let input=try read(directory,source+".bin")
                    let cross=try await account.prepareProofOriginal(input,material:code,proof:proof)
                    XCTAssertEqual(cross.byteCount,receipt.count)
                    await account.cancelOriginal(cross.id)
                }
            }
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
                XCTAssertEqual(Array(reports.prefix(3)),old)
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
            do { _=try await again.prepareLocalSaving(["bank","1095","reserve","100"]); XCTFail() } catch {}
            let reserve=try await again.prepareLocalSaving(["bank","1078","reserve","100"])
            try await again.confirmLocal(reserve.token)
            let fourth=try await again.prepareLocalMonth("2024-02")
            try await again.confirmLocal(fourth.token)
            let release=try await again.prepareLocalSaving(["bank","0"])
            try await again.confirmLocal(release.token)
            let fifth=try await again.prepareLocalMonth("2024-02")
            try await again.confirmLocal(fifth.token)
            try await verify(142,328)
            let versions=try await again.localMonths("2024-02")
            let ask=ProtectedMonthQuestion()
            for (index,expected) in [(5,"期末预留 0"),(4,"可分配 978")] {
                let query=try await ask.prepare(.branch(again),report:versions[index-1],version:index,metric:.saving,page:0)
                let answer=try await ask.answer(query)
                XCTAssertTrue(answer.contains(expected))
            }
            let oldService=try await again.current()
            let pending=try await oldService.prepareProofOriginal(file,material:code,proof:proof)
            let unlink=try await again.prepareLocalProof(proof,document:nil)
            try await again.confirmLocal(unlink.token)
            do { try await again.verifyLocalProof(proof,document:preview.id);XCTFail() } catch {}
            let target=try XCTUnwrap(ledger.proofs[proof]?.tx)
            let link=try await again.prepareLocalProof(target,document:preview.id)
            try await again.confirmLocal(link.token)
            do { try await oldService.confirmProofOriginal(pending.id);XCTFail() } catch {}
            let price=try await again.prepareLocalPosition(["bank","fund","0","2024-03-01","quote","0","1300","0","manual"])
            XCTAssertTrue(price.detail.contains("市值 7800"))
            try await again.confirmLocal(price.token)
            let paid=try XCTUnwrap(ledger.dues.values.first)
            XCTAssertEqual(paid.fields[4],"paid")
            let due=try await again.prepareLocalDue(Array(paid.fields.prefix(4))+["open"])
            try await again.confirmLocal(due.token)
            let match=try await again.prepareLocalDue(Array(paid.fields.prefix(6)))
            try await again.confirmLocal(match.token)
            let budget=try await again.prepareLocalBudget(["food","2024-02","positive","80","180","100"])
            try await again.confirmLocal(budget.token)
            try await verify(148,328)
            let end=try await again.localSummary()
            XCTAssertTrue(end.contains("已用 137，剩余 43"))
            XCTAssertTrue(end.contains("可用 143"))
            let finalReports=try await again.localMonths("2024-02")
            XCTAssertEqual(versions,finalReports)
            XCTAssertTrue(finalReports[4].positions.contains("市值 7200"))
            let advance=try XCTUnwrap(ledger.claimLinks.keys.first)
            let repayments=Array(try XCTUnwrap(ledger.claimLinks[advance]).dropFirst())
            let clear=try await again.prepareLocalClaim(advance,payments:nil)
            try await again.confirmLocal(clear.token)
            let sixth=try await again.prepareLocalMonth("2024-02")
            try await again.confirmLocal(sixth.token)
            let renew=try await again.prepareLocalClaim(advance,payments:repayments)
            try await again.confirmLocal(renew.token)
            let seventh=try await again.prepareLocalMonth("2024-02")
            try await again.confirmLocal(seventh.token)
            try await verify(150,328)
            let all=try await again.localMonths("2024-02")
            XCTAssertEqual(all.count,7)
            for (number,page,text) in [(6,0,"期末待收 0"),(7,0,"期末待收 30000"),(7,1,advance)] {
                let token=try await ask.prepare(.branch(again),report:all[number-1],version:number,metric:.receivable,page:page)
                let value=try await ask.answer(token)
                XCTAssertTrue(value.contains(text))
                if page==1 {
                    for key in [advance]+repayments {
                        let op=try XCTUnwrap(all[6].rows[key]?.operation)
                        XCTAssertTrue(value.contains(op))
                    }
                }
            }
            if name==writer {
                // Reopen the whole package with a fresh session and fresh device storage.
                let current=try await again.current()
                let whole=try await current.beginLocalBackup(includingOriginals:true)
                let package=try await current.confirmLocalBackup(id:whole.id,reentered:whole.material)
                let scope2=FinanceSession.Scope(owner:"42",device:financeID(),session:financeID(),epoch:"1",generation:1)
                let device=try FinanceSession(scope:scope2,foreground:true,unlocked:true,writable:true)
                let migrated=try WritableBranches(session:device,root:root.appendingPathComponent(financeID()),master:SymmetricKey(size:.bits256),book:seed.bookID)
                let copy=try await migrated.prepare(package,material:whole.material)
                try await migrated.confirm(copy.token)
                try await migrated.verifyLocalProof(proof,document:preview.id)
                let result=try await migrated.localMonths("2024-02")
                XCTAssertEqual(result,all)
                let output=try await settle(migrated,codec:codec)
                try await migrated.close()
                if let target=env["CONNOR_RESUMED_OUTPUT"] {
                    try output.write(to:URL(fileURLWithPath:target),options:.withoutOverwriting)
                }
            }
            try await again.close()
        }
        if let out=env["CONNOR_RECEIPT_OUTPUT"] { try own.write(to:URL(fileURLWithPath:out),options:.withoutOverwriting) }
        print("Accepted original and matching restored proof")
    }
}
