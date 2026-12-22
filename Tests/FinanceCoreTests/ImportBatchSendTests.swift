#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class ImportBatchSendTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private var file: URL { root.appendingPathComponent("ledger") }
    private let device = financeID()
    private let signer = Curve25519.Signing.PrivateKey()
    private let master = SymmetricKey(size: .bits256), source = SymmetricKey(data: Data(repeating: 3, count: 32))
    private let keys = ["1": SymmetricKey(data: Data(repeating: 4, count: 32)), "2": SymmetricKey(size: .bits256)]
    private let seed = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                               accounts: ["bank": .asset, "food": .expense], liquid: ["bank"],
                               bookID: "00000000-0000-4000-8000-000000000001")
    private let mapping = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: ["绑定卡": "bank"])

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func service(epoch: String = "1", reopen: Bool = false, at destination: URL? = nil) throws -> FinanceService {
        let file = destination ?? self.file
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scope = FinanceSession.Scope(owner: "42", device: device, session: financeID(), epoch: epoch, generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let local: Journal
        if reopen {
            let data = try Data(contentsOf: file)
            let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: master, authenticating: session.storageBinding)
            local = try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
        } else { local = seed }
        return FinanceService(isolated: local, file: file, session: session, sourceKey: source, testKey: master)
    }

    private func grant(_ service: FinanceService, version: Int64 = 1, enabled: Bool = true) -> ImportSendAccess {
        ImportSendAccess(session: service.session, book: seed.bookID, signingKey: signer.publicKey.rawRepresentation,
                         enabled: enabled, version: version, keys: keys)
    }

    private func rows(_ count: Int) throws -> Data {
        struct Sample: Decodable { let header, template: String }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "import-resume-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        var text = sample.header + "\n"
        for i in 1...count { text += sample.template.replacingOccurrences(of: "{n}", with: String(format: "%05d", i)) + "\n" }
        return Data(text.utf8)
    }

    private func confirm(_ local: FinanceService, _ access: ImportSendAccess, count: Int) async throws -> String {
        let selection = try await local.syntheticWallet(rows(count))
        let review = try await local.reviewWalletForSending(id: selection.id, mapping: mapping, access: access)
        let preview = try XCTUnwrap(review.approval)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        return try await local.confirmFromNativeView(preview)
    }

    func testRecoveredLedgerContinuesLocallyWithoutReissuingOriginals() async throws {
        let host = try service(), access = grant(host)
        let setup = try await host.prepareSharedEntry(.init(kind: .setup), access: access)
        let initial = try await host.confirmEntity(setup.ticket, access: access)
        let draft = try await host.beginReviewedBackup(includingOriginals: true, access: access)
        let archive = try await host.confirmLocalBackup(id: draft.id, reentered: draft.material)
        let path = root.appendingPathComponent("branches")
        let lab = try WritableBranches(session: host.session, root: path, master: master, book: seed.bookID)
        let stage = try await lab.prepare(archive, material: draft.material)
        try await lab.confirm(stage.token)
        let old = try await lab.current()
        let input = EntityEntry(kind: .expense, date: "2024-02-29", funding: "bank", other: "food", minor: "123")
        let cancelled = try await lab.prepareLocal(input)
        await lab.cancelLocal(cancelled.token)
        do { try await lab.confirmLocal(cancelled.token); XCTFail() } catch {}
        let transaction = try await lab.prepareLocal(input)
        try await lab.confirmLocal(transaction.token)
        let plan = try await lab.prepareLocalBudget(["food","2024-02","positive","80","200","100"])
        XCTAssertTrue(plan.detail.contains("可用 177"))
        try await lab.confirmLocal(plan.token)
        let revision = try await lab.prepareLocalBudget(["food","2024-02","positive","80","300","100"])
        try await lab.confirmLocal(revision.token)
        for item in [EntityEntry(kind: .asset, funding: "reserve", other: "备用金"),
                     EntityEntry(kind: .mapping, funding: "wallet", other: "reserve"),
                     EntityEntry(kind: .rule, funding: "商户甲", other: "food")] {
            let change = try await lab.prepareLocal(item)
            try await lab.confirmLocal(change.token)
        }
        do {
            _ = try await lab.prepareLocal(.init(kind: .asset, funding: "reserve", other: "备用金", archived: true))
            XCTFail()
        } catch {}
        let period = try await lab.prepareLocalMonth("2024-02")
        try await lab.confirmLocal(period.token)
        do { _ = try await lab.prepareLocalMonth("2024-02"); XCTFail() } catch {}
        do { _ = try await old.snapshot(); XCTFail() } catch {}
        do { try await lab.confirmLocal(transaction.token); XCTFail() } catch {}
        let other = try await lab.prepare(archive, material: draft.material)
        try await lab.confirm(other.token)
        let zero = try await lab.localSummary()
        XCTAssertTrue(zero.contains("费用 0"))
        let back = try await lab.prepareRollback(material: draft.material)
        try await lab.confirm(back.token)
        let active = try await lab.current()
        let copy = try await active.beginLocalBackup(includingOriginals: true)
        let sealed = try await active.confirmLocalBackup(id: copy.id, reentered: copy.material)
        let again = try await lab.prepare(sealed, material: copy.material)
        try await lab.confirm(again.token)
        try await lab.close()
        let reopened = try WritableBranches(session: host.session, root: path, master: master, book: seed.bookID)
        let summary = try await reopened.localSummary()
        XCTAssertTrue(summary.contains("费用 123"))
        let reports = try await reopened.localMonths("2024-02")
        XCTAssertEqual(reports.map { $0.totals.expense }, [123])
        let final = try await reopened.current()
        let local = try await final.beginLocalBackup()
        let package = try await final.confirmLocalBackup(id: local.id, reentered: local.material)
        let payload = try JSONDecoder().decode(AppleBackup.self, from: BackupContainer.open(package, material: local.material))
        XCTAssertEqual(payload.frozen?.packets, [initial])
        XCTAssertTrue(summary.contains("可用 277"))
        var audit = try XCTUnwrap(payload.frozen?.audit)
        XCTAssertEqual(audit.localChanges?.count, 6)
        XCTAssertTrue(summary.contains("wallet → reserve"))
        XCTAssertTrue(summary.contains("商户甲 → food"))
        audit.localChanges?.reverse()
        XCTAssertThrowsError(try audit.verify(seed))
        let inbox = try await final.inboxSnapshot()
        XCTAssertNil(inbox.pendingEntities)
        try await reopened.close()
    }

    func testPendingEntitiesRemainOpaqueAndDormantThroughBranchReexport() async throws {
        let host = try service(), access = grant(host)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        let body = try JSONEncoder().encode(sample.operations[0])
        let first = try await host.prepareEntity(body, access: access)
        let packet = try await host.confirmEntity(first.ticket, access: access)
        let backup = try await host.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(backup.preview.frozenCount, 1)
        let archive = try await host.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let lab = try WritableBranches(session: host.session, root: root.appendingPathComponent("branches"),
                                       master: master, book: seed.bookID)
        let preview = try await lab.prepare(archive, material: backup.material)
        XCTAssertEqual(preview.summary.frozenCount, 1)
        try await lab.confirm(preview.token)
        let active = try await lab.current()
        let copy = try await active.beginLocalBackup()
        let sealed = try await active.confirmLocalBackup(id: copy.id, reentered: copy.material)
        let payload = try JSONDecoder().decode(AppleBackup.self, from: BackupContainer.open(sealed, material: copy.material))
        XCTAssertEqual(payload.frozen?.packets, [packet])
        let queue = try await active.inboxSnapshot()
        XCTAssertNil(queue.pendingEntities)
        try await lab.close()
    }

    func testSupplementActivationRequiresExactTargetAndDoesNotInheritDonorHistory() async throws {
        let host = try service()
        func add() async throws {
            let row = try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",500),Entry("bank",-500)])
            let command = Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
                changes:[Revision(txID:row.id,parent:nil,replacement:row)])
            let preview = try await host.preparePostingForSending(command,access:grant(host))
            _ = try await host.confirmFromNativeView(preview)
        }
        try await add()
        let journal = try await host.snapshot()
        let tx = try XCTUnwrap(journal.ledger.transactions.first)
        let item = try await host.prepareOriginal(Data("target".utf8))
        try await host.confirmOriginal(item.id)
        let link = try await host.prepareOriginalLink(item.id,transaction:tx.id,attaching:true)
        _ = try await host.confirmFromNativeView(link)
        let first = try await host.beginLocalBackup()
        let original = try await host.confirmLocalBackup(id:first.id,reentered:first.material)
        let target = try await host.prepareReadOnlyRestore(original,material:first.material)
        try await host.confirmReadOnlyRestore(id:target.id)
        try await add()
        let extra = try await host.prepareOriginal(Data("extra".utf8))
        try await host.confirmOriginal(extra.id)
        let second = try await host.beginLocalBackup(includingOriginals:true)
        let full = try await host.confirmLocalBackup(id:second.id,reentered:second.material)
        let donor = try await host.prepareReadOnlyRestore(full,material:second.material)
        try await host.confirmReadOnlyRestore(id:donor.id)
        let fixed = try await host.prepareSupplement(target:target.id,material:first.material,donor:donor.id,donorMaterial:second.material)
        try await host.confirmReadOnlyRestore(id:fixed.id)
        for (slot,raw) in [(target.id,original),(fixed.id,full)] {
            do { _ = try await host.assembleStored(slot,original:raw,material:first.material); XCTFail() } catch {}
        }
        let bundle = try await host.assembleStored(fixed.id,original:original,material:first.material)
        let lab = try WritableBranches(session:host.session,root:root.appendingPathComponent("repaired"),master:master,book:seed.bookID)
        let stage = try await lab.prepare(bundle,material:first.material)
        XCTAssertEqual(stage.summary.originalIDs,[item.id])
        XCTAssertEqual(stage.summary.postingCount,1)
        try await lab.confirm(stage.token)
        let active = try await lab.current()
        let branch = try await active.snapshot()
        XCTAssertEqual(branch.ledger.transactions.count,1)
        let unchanged = try await host.snapshot()
        XCTAssertEqual(unchanged.ledger.transactions.count,2)
        try await lab.close()
    }

    func testPendingHistoryDoesNotAuthorizeDeliveryAfterRecovery() async throws {
        let host = try service()
        let row = try Posting(id: financeID(), business_date: "2024-02-29", entries: [Entry("food", 500), Entry("bank", -500)])
        let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                               changes: [Revision(txID: row.id, parent: nil, replacement: row)])
        let preview = try await host.preparePostingForSending(command, access: grant(host))
        let id = try await host.confirmFromNativeView(preview)
        let backup = try await host.beginLocalBackup(includingOriginals: true)
        let raw = try await host.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let lab = try WritableBranches(session: host.session, root: root.appendingPathComponent("branches"),
                                       master: master, book: seed.bookID)
        let review = try await lab.prepare(raw, material: backup.material)
        XCTAssertEqual(review.summary.pendingOperations, [id])
        try await lab.confirm(review.token)
        let active = try await lab.current(), server = Server()
        let client = SyntheticFinancePull(scope: active.session.scope, signer: signer) { try await server.transport($0) }
        do { _ = try await active.sendPosting(id, access: grant(active), transport: client); XCTFail() }
        catch FinanceError.denied {}
        let offered = await server.offered
        XCTAssertTrue(offered.isEmpty)
        let fresh = try await active.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(fresh.preview.pendingOperations, [id])
        try await lab.close()
    }

    func testUnbookedPaymentNeedsExplicitRecheckOnSuccess() async throws {
        let local=try service()
        func inspect(_ status:String) async throws -> WalletReview {
            let csv="交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n" +
                "2026-01-03 12:00:00,购买,a,b,支出,30,绑定卡,\(status),x,m,z\n"
            let picked=try await local.syntheticWallet(Data(csv.utf8))
            return try await local.reviewWallet(id:picked.id,mapping:mapping)
        }
        let failed=try await inspect("支付失败")
        XCTAssertNil(failed.approval)
        let state=try XCTUnwrap(failed.rows.incomplete.first)
        await local.cancel()
        do { _=try await local.reviewPaymentStatus(state); XCTFail() } catch {}
        let another=try await inspect("支付失败")
        let review=try await local.reviewPaymentStatus(XCTUnwrap(another.rows.incomplete.first))
        _=try await local.confirmFromNativeView(review)
        let observed=try await local.snapshot()
        XCTAssertTrue(observed.ledger.transactions.isEmpty)
        XCTAssertEqual(try observed.verifiedReplay().recordedPayments[state.key],state)
        let backup=try await local.beginLocalBackup(includingOriginals:true)
        let package=try await local.confirmLocalBackup(id:backup.id,reentered:backup.material)
        _=try await local.previewLocalBackup(package,material:backup.material)
        await local.cancel()
        let paid=try await inspect("支付成功")
        XCTAssertEqual(paid.rows.recovered[2],"支付失败")
        let ticket=try XCTUnwrap(paid.approval)
        do { _=try await local.confirmFromNativeView(ticket); XCTFail() } catch FinanceError.denied {}
        _=try await local.confirmFromNativeView(ticket,rechecked:true)
        let again=try await inspect("支付成功")
        XCTAssertNil(again.approval)
        let journal=try await local.snapshot()
        XCTAssertEqual(try journal.summary().expense,3000)
    }

    func testRefundBeforePaymentOnWritableBranch() async throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let scope=FinanceSession.Scope(owner:"42",device:device,session:financeID(),epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true)
        let journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"hold":.liability,"food":.expense],
                            liquid:["bank"],bookID:seed.bookID)
        let host=FinanceService(isolated:journal,file:file,session:session,sourceKey:source,testKey:master)
        let csv="交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n" +
            "2026-01-03 12:00:00,退款,a,b,收入,30,绑定卡,退款成功,x,m,z\n" +
            "2026-01-01 12:00:00,购买,a,b,支出,100,绑定卡,支付成功,x,m,z\n"
        func read(_ local:FinanceService) async throws -> WalletReview {
            let picked=try await local.syntheticWallet(Data(csv.utf8))
            return try await local.reviewWallet(id:picked.id,mapping:mapping)
        }
        let review=try await read(host)
        let key=try XCTUnwrap(review.rows.refunds.first?.key)
        await host.cancel()
        do { _=try await host.reviewWalletRefund(key,asset:"bank",liability:"hold"); XCTFail() } catch {}
        let fresh=try await read(host)
        XCTAssertNotNil(fresh.approval)
        let receipt=try await host.reviewWalletRefund(key,asset:"bank",liability:"hold")
        _=try await host.confirmFromNativeView(receipt)
        let original=try await host.snapshot()
        XCTAssertEqual(original.ledger.transactions.count,1)
        let backup=try await host.beginLocalBackup(includingOriginals:true)
        let package=try await host.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let folder=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:session,root:folder,master:master,book:seed.bookID)
        let preview=try await lab.prepare(package,material:backup.material)
        try await lab.confirm(preview.token)
        let active=try await lab.current()
        let next=try await read(active)
        XCTAssertTrue(next.rows.refunds.isEmpty)
        XCTAssertEqual(next.rows.added,[3])
        _=try await active.confirmFromNativeView(XCTUnwrap(next.approval))
        let updated=try await active.snapshot()
        let purchase=try XCTUnwrap(updated.ledger.transactions.first { $0.refundHold==nil })
        let deposit=try XCTUnwrap(updated.unclaimedRefunds.first)
        let match=try updated.matchRefund(deposit.id,purchase:purchase.id,expense:"food")
        let approve=try await active.prepare(match)
        _=try await active.confirmFromNativeView(approve)
        try await lab.close()
        let resumed=try WritableBranches(session:session,root:folder,master:master,book:seed.bookID)
        let opened=try await resumed.current()
        let verified=try await opened.snapshot()
        XCTAssertTrue(verified.unclaimedRefunds.isEmpty)
        XCTAssertEqual(try verified.summary().expense,7000)
        let retry=try await read(opened)
        XCTAssertNil(retry.approval)
        XCTAssertTrue(retry.rows.refunds.isEmpty)
        try await resumed.close()
        let untouched=try await host.snapshot()
        XCTAssertEqual(untouched.ledger.transactions.count,1)
    }

    func testBoundWalletKeyAcrossFreshDevicesReexportAndRollback() async throws {
        let host = try service()
        func importRows(_ local: FinanceService, _ count: Int, added: Int) async throws {
            let selection = try await local.syntheticWallet(rows(count))
            let result = try await local.reviewWallet(id: selection.id, mapping: mapping)
            XCTAssertEqual(result.rows.added.count, added)
            XCTAssertEqual(result.rows.preview.duplicates.count, count-added)
            if added == 0 { XCTAssertNil(result.approval) }
            else { _ = try await local.confirmFromNativeView(XCTUnwrap(result.approval)) }
        }
        func destination() throws -> WritableBranches {
            let scope = FinanceSession.Scope(owner: "42", device: financeID(), session: financeID(), epoch: "1", generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return try WritableBranches(session: session, root: root.appendingPathComponent(financeID()),
                                        master: SymmetricKey(size: .bits256), book: seed.bookID)
        }
        try await importRows(host, 2, added: 2)
        let draft = try await host.beginLocalBackup(includingOriginals: true)
        let package = try await host.confirmLocalBackup(id: draft.id, reentered: draft.material)
        let lab = try destination()
        let initial = try await lab.prepare(package, material: draft.material)
        XCTAssertFalse(initial.summary.missingSourceKey)
        XCTAssertFalse(initial.summary.missingMappings)
        try await lab.confirm(initial.token)
        let active = try await lab.current()
        try await importRows(active, 2, added: 0)
        try await importRows(active, 3, added: 1)
        let copy = try await active.beginLocalBackup(includingOriginals: true)
        let updated = try await active.confirmLocalBackup(id: copy.id, reentered: copy.material)
        let replacement = try await lab.prepare(package, material: draft.material)
        try await lab.confirm(replacement.token)
        let back = try await lab.prepareRollback(material: draft.material)
        try await lab.confirm(back.token)
        try await importRows(lab.current(), 3, added: 0)
        try await lab.close()
        let last = try destination()
        let restored = try await last.prepare(updated, material: copy.material)
        try await last.confirm(restored.token)
        let current = try await last.current()
        try await importRows(current, 3, added: 0)
        let selection = try await current.syntheticWallet(rows(4))
        do { _ = try await current.reviewWalletForSending(id: selection.id, mapping: mapping, access: grant(current)); XCTFail() }
        catch FinanceError.denied {}
        try await last.close()
        let original = try await host.snapshot()
        XCTAssertEqual(original.ledger.transactions.count, 2)
    }

    private func chainBallot(_ rows:[FinanceInbox.Delivery],names:[String],votes:[EntityStream.Edit],
                             key:SymmetricKey) async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_CHAIN"] else { return }
        let author=try XCTUnwrap(env["CONNOR_CHAIN_AUTHOR"])
        let local=try service(at:root.appendingPathComponent(financeID()))
        let rotated=SymmetricKey(data:Data(repeating:31,count:32))
        let access=ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:2,keys:["1":key,"2":rotated])
        var stream=rows
        func append(_ name:String,writer:String,using secret:SymmetricKey) throws -> [EntityStream.Edit] {
            let index=try XCTUnwrap(names.firstIndex(of:writer))
            let url=URL(fileURLWithPath:path).appendingPathComponent(name+".json")
            let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
            return try batch.map { record in
                stream.append(.init(cursor:String(stream.count+1),deviceId:rows[index*26].deviceId,
                                    recordId:record.recordId,envelope:record.envelope))
                return try EntityStream.parse(record.open(owner:"42",epoch:"1",key:secret),book:seed.bookID)
            }
        }
        func receive(_ start:Int,_ stop:Int) async throws {
            let page=FinanceInbox.Page(records:Array(stream[start..<stop]),nextCursor:String(stop),highWater:String(max(stop,176)),hasMore:stop<176)
            try await local.receivePage(scope:local.session.scope,after:String(start),data:JSONEncoder().encode(page))
        }
        let links=try append("links",writer:"windows",using:key)
        XCTAssertEqual(links.count,2)
        try await receive(0,100)
        try await receive(100,176)
        let before=try await local.inspectEntities(access)
        let ab=votes[try XCTUnwrap(names.firstIndex(of:author))]
        let b=try XCTUnwrap(ab.affected_ids.first { links[0].affected_ids.contains($0) })
        let a=try XCTUnwrap(ab.affected_ids.first { $0 != b })
        let c=try XCTUnwrap(links[0].affected_ids.first { $0 != b })
        let d=try XCTUnwrap(links[1].affected_ids.first { $0 != c })
        XCTAssertEqual([a,b,c,d].compactMap { before.heads[$0]?.count },[6,7,2,1])
        let choices=[a:ab.op_id,b:links[0].op_id,c:links[0].op_id,d:links[1].op_id]
        let preview=try await local.prepareCombined(choices,displayed:before,access:access)
        if let destination=env["CONNOR_CHAIN_OUTPUT"] {
            let record=try await local.confirmEntity(preview.ticket,access:access)
            let edit=try EntityStream.parse(record.open(owner:"42",epoch:"1",key:rotated),book:seed.bookID)
            XCTAssertEqual(edit.parents.count,8)
            let result=try await local.inspectEntities(access)
            XCTAssertEqual(try EntityLedger(result).totals.knownAssets,author=="mac" ? 66:65)
            try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
            print("Chain ballot saved")
            return
        }
        var decisions=[String:EntityStream.Edit]()
        for name in names.reversed() {
            let packet=try append(name,writer:name,using:rotated)
            XCTAssertEqual(packet.count,1)
            decisions[name]=packet.first
        }
        try await receive(176,181)
        do { _=try await local.confirmEntity(preview.ticket,access:access);XCTFail() } catch {}
        let five=try await local.inspectEntities(access)
        let early=try XCTUnwrap(decisions[names.last!])
        let held=try await local.prepareCombined(choices.mapValues { _ in early.op_id },displayed:five,access:access)
        try await receive(181,182)
        do { _=try await local.confirmEntity(held.ticket,access:access);XCTFail() } catch {}
        if let mixedPath=env["CONNOR_MIXED_ADJUST"] {
            try await checkMixedEnvelopes(stream,names:names,path:mixedPath,key:key,rotated:rotated)
        }
        let six=try await local.inspectEntities(access)
        XCTAssertEqual(six.conflicts.count,4)
        let winner=try XCTUnwrap(decisions["windows"])
        let selected=choices.mapValues { _ in winner.op_id }
        let material=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let history=try await local.confirmSharedHistory(id:material.id,reentered:material.material,includeFrozen:false)
        let branchRoot=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:local.session,root:branchRoot,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([history],material:material.material,template:seed)
        try await lab.confirm(stage.token)
        let available=try await lab.decisionList()
        let chosen=try await lab.prepareLocalDecision(selected,displayed:available)
        try await lab.confirmLocal(chosen.token)
        let merged=try await lab.decisionList()
        XCTAssertEqual(try EntityLedger(merged.view).totals.knownAssets,70)
        let edits=try fourCorrections(merged.view,ids:selected.keys.sorted())
        let grouped=try await lab.prepareLocalCorrections(edits,displayed:merged)
        try await lab.confirmLocal(grouped.token)
        do { _=try await lab.prepareLocalCorrections(edits,displayed:merged); XCTFail() } catch {}
        try await lab.close()
        let reopened=try WritableBranches(session:local.session,root:branchRoot,master:master,book:seed.bookID)
        let check=try await reopened.decisionList()
        XCTAssertEqual(try EntityLedger(check.view).totals.knownAssets,66)
        try await reopened.close()
        let last=try await local.prepareCombined(selected,displayed:six,access:access)
        _=try await local.confirmEntity(last.ticket,access:access)
        let done=try await local.inspectEntities(access)
        XCTAssertTrue(done.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(done).totals.knownAssets,70)
        XCTAssertEqual(try done.month("2024-03").operations.count,179)
        let group=try await local.prepareSharedCorrections(edits,access:access,displayed:done)
        _=try await local.confirmEntity(group.ticket,access:access)
        do { _=try await local.prepareSharedCorrections(edits,access:access,displayed:done); XCTFail() } catch {}
        let revised=try await local.inspectEntities(access)
        XCTAssertEqual(try EntityLedger(revised).totals.knownAssets,66)
        XCTAssertEqual(try revised.month("2024-03").operations.count,180)
        XCTAssertEqual(Set(selected.keys.compactMap { revised.values[$0]?.operation }).count,1)
        try await checkConcurrentVoid(local,access,original:a,ids:[a,b,c,d],before:done,after:revised,key:rotated)
        print("Chain six-way passed")
    }

    private func checkMixedEnvelopes(_ base:[FinanceInbox.Delivery],names:[String],path:String,
                                     key:SymmetricKey,rotated:SymmetricKey) async throws {
        let local=try service(at:root.appendingPathComponent(financeID()))
        let access=ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:2,keys:["1":key,"2":rotated])
        let bytes=try Data(contentsOf:URL(fileURLWithPath:path))
        let records=try JSONDecoder().decode([FinanceRecord].self,from:bytes)
        XCTAssertEqual(records.count,5)
        XCTAssertEqual(base.count,182)
        var stream=base
        for (i,record) in records.enumerated() {
            let index=try XCTUnwrap(names.firstIndex(of:i==2 ? "android":"windows"))
            stream.append(.init(cursor:String(stream.count+1),deviceId:base[index*26].deviceId,
                                recordId:record.recordId,envelope:record.envelope))
        }
        var at=0
        for count in [100,182,183,184,185,186,187] {
            let page=FinanceInbox.Page(records:Array(stream[at..<count]),nextCursor:String(count),
                                       highWater:String(max(count,182)),hasMore:count<182)
            try await local.receivePage(scope:local.session.scope,after:String(at),data:JSONEncoder().encode(page))
            at=count
            if count<=182 { continue }
            let view=try await local.inspectEntities(access)
            XCTAssertEqual(view.history.count,count-4)
            if count==185 { XCTAssertEqual(view.conflicts.count,1) }
            else {
                let expected:[Int: Int64]=[183:70,184:66,186:108,187:146]
                XCTAssertEqual(try EntityLedger(view).totals.knownAssets,try XCTUnwrap(expected[count]))
            }
        }
        if let directory=ProcessInfo.processInfo.environment["CONNOR_BUDGET_VOID_READ"] {
            try await verifyBudgetPeers(stream,names:names,directory:directory,key:key,rotated:rotated)
        }
        let backup=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let data=try await local.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
        let folder=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([data],material:backup.material,template:seed)
        try await lab.confirm(stage.token)
        try await lab.close()
        let saved=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let result=try await saved.decisionList()
        XCTAssertEqual(try EntityLedger(result.view).totals.knownAssets,146)
        let ledger=try EntityLedger(result.view)
        let selected=try XCTUnwrap(ledger.ledger.transactions.first {
            $0.business_date=="2024-03-02" && $0.entries.contains(where:{ $0.account=="fees" && $0.amount==9 }) &&
            $0.entries.contains(where:{ $0.account=="food" && $0.amount==29 })
        })
        let c=try XCTUnwrap(ledger.ledger.transactions.first {
            $0.business_date=="2024-03-02" && $0.entries.last?.amount == -44
        }?.id)
        let combined=try await saved.prepareLocalBudget(["food","2024-02","positive","80","181","123"],cancel:c+","+selected.id)
        try await saved.confirmLocal(combined.token)
        let multi=try await saved.decisionList()
        XCTAssertEqual(try EntityLedger(multi.view).totals.knownAssets,228)
        let fresh=try await saved.prepareGraphs([data],material:backup.material,template:seed)
        try await saved.confirm(fresh.token)
        let change=try await saved.prepareLocalBudget(["food","2024-02","positive","80","181","121"],cancel:selected.id)
        try await saved.confirmLocal(change.token)
        let amended=try await saved.decisionList()
        XCTAssertEqual(try EntityLedger(amended.view).totals.knownAssets,184)
        try await saved.close()
        if let destination=ProcessInfo.processInfo.environment["CONNOR_MANY_OUTPUT"] {
            let basis=try await local.inspectEntities(access)
            let draft=try await local.prepareSharedBudget(["food","2024-02","positive","80","181","123"],
                cancel:c+","+selected.id,access:access,displayed:basis)
            let emitted=try await local.confirmEntity(draft.ticket,access:access)
            let updated=try await local.inspectEntities(access)
            XCTAssertEqual(updated.history.count,184)
            XCTAssertEqual(try EntityLedger(updated).totals.knownAssets,228)
            try JSONEncoder().encode([emitted]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
        } else {
            try await checkBudgetVoid(local,access:access,rotated:rotated,base:result.view)
        }
        print("Mixed adjustments 187 passed")
    }

    private func verifyBudgetPeers(_ input:[FinanceInbox.Delivery],names:[String],directory:String,
                                   key:SymmetricKey,rotated:SymmetricKey) async throws {
        let local=try service(at:root.appendingPathComponent(financeID()))
        let access=ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:2,keys:["1":key,"2":rotated])
        var packets=input
        var edits=[EntityStream.Edit]()
        for name in ["windows","android","linux","harmony","mac","ios"] {
            let url=URL(fileURLWithPath:directory).appendingPathComponent(name+".json")
            let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
            XCTAssertEqual(batch.count,1)
            let packet=try XCTUnwrap(batch.first)
            let index=try XCTUnwrap(names.firstIndex(of:name))
            packets.append(.init(cursor:String(packets.count+1),deviceId:input[index*26].deviceId,
                                 recordId:packet.recordId,envelope:packet.envelope))
            let raw=try packet.open(owner:"42",epoch:"1",key:rotated)
            edits.append(try EntityStream.parse(raw,book:seed.bookID))
        }
        let winner=try XCTUnwrap(edits.first)
        XCTAssertEqual(winner.affected_ids.count,2)
        var at=0
        for limit in [100,192,193] {
            let page=FinanceInbox.Page(records:Array(packets[at..<limit]),nextCursor:String(limit),
                                       highWater:String(max(192,limit)),hasMore:limit<192)
            try await local.receivePage(scope:local.session.scope,after:String(at),data:JSONEncoder().encode(page))
            at=limit
        }
        let disputed=try await local.inspectEntities(access)
        XCTAssertEqual(disputed.history.count,189)
        XCTAssertEqual(disputed.conflicts,Set(winner.affected_ids))
        for id in winner.affected_ids { XCTAssertEqual(disputed.heads[id]?.count,6) }
        let ids=winner.affected_ids
        XCTAssertThrowsError(try disputed.combine([ids[0]:edits[0].op_id,ids[1]:edits[1].op_id],book:seed.bookID))
        if let dir=ProcessInfo.processInfo.environment["CONNOR_MANY_READ"] {
            try await checkManyPackets(local,access:access,rotated:rotated,names:names,input:input,dir:dir,old:winner)
            return
        }
        let choice=Dictionary(uniqueKeysWithValues:winner.affected_ids.map { ($0,winner.op_id) })
        let decision=try await local.prepareCombined(choice,displayed:disputed,access:access)
        _=try await local.confirmEntity(decision.ticket,access:access)
        let done=try await local.inspectEntities(access)
        XCTAssertEqual(done.history.count,190)
        XCTAssertTrue(done.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(done).totals.knownAssets,184)
        let recent=Set(edits.map(\.op_id))
        let previous=try disputed.history.values.filter { !recent.contains($0.op_id) }.map { try JSONEncoder().encode($0) }
        let basis=try EntityStream.replay(previous,book:seed.bookID)
        try checkMultiRemoval(previous:disputed,basis:basis,winner:winner)
        try await checkLateVotes(local,access:access,key:rotated,basis:basis,done:done,ids:ids)
        print("Budget peers six-way passed")
    }

    private func checkManyPackets(_ original:FinanceService,access:ImportSendAccess,rotated:SymmetricKey,names:[String],
                                  input:[FinanceInbox.Delivery],dir:String,old:EntityStream.Edit) async throws {
        var batch=[FinanceInbox.Delivery]()
        var edits=[EntityStream.Edit]()
        for name in ["windows","android","linux","harmony","mac","ios"] {
            let url=URL(fileURLWithPath:dir).appendingPathComponent(name+".json")
            let items=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
            XCTAssertEqual(items.count,1)
            let packet=try XCTUnwrap(items.first)
            let index=try XCTUnwrap(names.firstIndex(of:name))
            batch.append(.init(cursor:String(194+batch.count),deviceId:input[index*26].deviceId,
                               recordId:packet.recordId,envelope:packet.envelope))
            let raw=try packet.open(owner:"42",epoch:"1",key:rotated)
            edits.append(try EntityStream.parse(raw,book:seed.bookID))
        }
        let winner=try XCTUnwrap(edits.first)
        XCTAssertEqual(Set(edits.map { $0.op_id }).count,6)
        let ids=winner.affected_ids
        XCTAssertEqual(ids.count,3)
        for vote in edits {
            XCTAssertEqual(vote.body.changes,winner.body.changes)
            XCTAssertEqual(vote.parents,winner.parents)
        }
        let take=Dictionary(uniqueKeysWithValues:ids.map { ($0,winner.op_id) })
        let page=FinanceInbox.Page(records:Array(batch.prefix(5)),nextCursor:"198",highWater:"198",hasMore:false)
        try await original.receivePage(scope:original.session.scope,after:"193",data:JSONEncoder().encode(page))
        let before=try await original.inspectEntities(access)
        let expired=try await original.prepareCombined(take,displayed:before,access:access)
        let last=FinanceInbox.Page(records:Array(batch.suffix(1)),nextCursor:"199",highWater:"199",hasMore:false)
        try await original.receivePage(scope:original.session.scope,after:"198",data:JSONEncoder().encode(last))
        do { _=try await original.confirmEntity(expired.ticket,access:access); XCTFail() } catch {}
        let all=try await original.inspectEntities(access)
        XCTAssertEqual(all.history.count,195)
        XCTAssertEqual(all.conflicts,Set(ids))
        for id in ids { XCTAssertEqual(all.heads[id]?.count,old.affected_ids.contains(id) ? 12 : 6) }
        var wrong=take
        wrong[old.affected_ids[0]]=old.op_id
        XCTAssertThrowsError(try all.combine(wrong,book:seed.bookID))
        let backup=try await original.beginReviewedBackup(includingOriginals:false,access:access)
        let bytes=try await original.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
        let folder=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:original.session,root:folder,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([bytes],material:backup.material,template:seed)
        try await lab.confirm(stage.token)
        let displayed=try await lab.decisionList()
        let choice=try await lab.prepareLocalDecision(take,displayed:displayed)
        try await lab.confirmLocal(choice.token)
        let local=try await lab.decisionList()
        XCTAssertEqual(local.view.history.count,196)
        XCTAssertEqual(try EntityLedger(local.view).totals.knownAssets,228)
        try await lab.close()
        let draft=try await original.prepareCombined(take,displayed:all,access:access)
        _=try await original.confirmEntity(draft.ticket,access:access)
        let end=try await original.inspectEntities(access)
        XCTAssertEqual(end.history.count,196)
        XCTAssertTrue(end.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(end).totals.knownAssets,228)
        print("Budget peers multi 199 passed")
    }

    private func checkMultiRemoval(previous:EntityStream,basis:EntityStream,winner:EntityStream.Edit) throws {
        let ledger=try EntityLedger(basis)
        let d=try XCTUnwrap(winner.body.changes.first { $0[1]=="posting" }?[0])
        let plan=try XCTUnwrap(winner.body.changes.first { $0[1]=="budget" }?[0])
        let c=try XCTUnwrap(ledger.ledger.transactions.first {
            $0.business_date=="2024-03-02" && $0.entries.last?.amount == -44
        }?.id)
        let fields=["food","2024-02","positive","80","181","123"]
        for bad in [c+","+c,c+",",d+","+financeID()] {
            XCTAssertThrowsError(try EntityEntry.revisedBudget(basis,journal:seed,fields:fields,cancel:bad))
        }
        let joint=try EntityEntry.revisedBudget(basis,journal:seed,fields:fields,cancel:c+","+d)
        var raw=try previous.history.values.map { try JSONEncoder().encode($0) }
        raw.append(try JSONEncoder().encode(joint))
        let view=try EntityStream.replay(Array(raw.reversed())+raw,book:seed.bookID)
        XCTAssertEqual(view.history.count,190)
        XCTAssertEqual(view.linked(plan),[plan,c,d])
        XCTAssertEqual(view.heads[c]?.count,1)
        XCTAssertThrowsError(try view.combine([plan:winner.op_id,d:winner.op_id],book:seed.bookID))
        XCTAssertThrowsError(try view.combine([plan:winner.op_id,d:joint.op_id,c:joint.op_id],book:seed.bookID))
        for version in [joint.op_id,winner.op_id] {
            let vote=try view.combine([plan:version,d:version,c:joint.op_id],book:seed.bookID)
            try view.requireReviewedChoice(vote)
            let end=try EntityStream.replay(raw+[JSONEncoder().encode(vote)],book:seed.bookID)
            XCTAssertEqual(end.history.count,191)
            XCTAssertEqual(try EntityLedger(end).totals.knownAssets,228)
        }
    }

    private func checkLateVotes(_ local:FinanceService,access:ImportSendAccess,key:SymmetricKey,
                                basis:EntityStream,done:EntityStream,ids:[String]) async throws {
        func receive(_ edit:EntityStream.Edit,at index:Int) async throws {
            let record=try FinanceRecord.seal(JSONEncoder().encode(edit),owner:"42",epoch:"1",version:"2",key:key)
            let page=FinanceInbox.Page(records:[.init(cursor:String(index),deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)],
                                       nextCursor:String(index),highWater:String(index),hasMore:false)
            try await local.receivePage(scope:local.session.scope,after:String(index-1),data:JSONEncoder().encode(page))
        }
        let other=try EntityEntry.budget(basis,book:seed.bookID,fields:["food","2024-02","positive","80","181","122"])
        let plan=try XCTUnwrap(other.affected_ids.first)
        let posting=try XCTUnwrap(ids.first { $0 != plan })
        let retained=try XCTUnwrap(done.values[posting]?.operation)
        try await receive(other,at:194)
        let one=try await local.inspectEntities(access)
        XCTAssertEqual(one.history.count,191)
        XCTAssertEqual(one.conflicts,[plan])
        XCTAssertEqual(one.linked(plan),Set(ids))
        XCTAssertThrowsError(try one.combine([plan:other.op_id],book:seed.bookID))
        let keep=try one.combine([plan:retained,posting:retained],book:seed.bookID)
        let change=try await local.prepareCombined([plan:other.op_id,posting:retained],displayed:one,access:access)
        _=try await local.confirmEntity(change.ticket,access:access)
        let advanced=try await local.inspectEntities(access)
        XCTAssertEqual(advanced.history.count,192)
        let accepted=try XCTUnwrap(advanced.values[plan]?.operation)
        try await receive(keep,at:195)
        let both=try await local.inspectEntities(access)
        XCTAssertEqual(both.history.count,193)
        XCTAssertEqual(both.conflicts,Set(ids))
        for id in ids { XCTAssertEqual(both.heads[id]?.count,2) }
        XCTAssertThrowsError(try both.combine([plan:accepted,posting:keep.op_id],book:seed.bookID))
        let choices=[plan:accepted,posting:accepted]
        let backup=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let bytes=try await local.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
        let folder=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([bytes],material:backup.material,template:seed)
        try await lab.confirm(stage.token)
        let list=try await lab.decisionList()
        let review=try await lab.prepareLocalDecision(choices,displayed:list)
        try await lab.confirmLocal(review.token)
        try await lab.close()
        let restored=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let copied=try await restored.decisionList()
        XCTAssertEqual(copied.view.history.count,194)
        XCTAssertEqual(try EntityLedger(copied.view).totals.knownAssets,184)
        try await restored.close()
        let final=try await local.prepareCombined(choices,displayed:both,access:access)
        _=try await local.confirmEntity(final.ticket,access:access)
        let result=try await local.inspectEntities(access)
        XCTAssertEqual(result.history.count,194)
        XCTAssertEqual(result.values[plan]?.value,other.body.changes.first?[3])
        XCTAssertEqual(try EntityLedger(result).totals.knownAssets,184)
    }

    private func checkCompetingAmount(_ basis:EntityStream,after:EntityStream,posting:String,budget:String) throws {
        let other=EntityEntry(kind:.amend,other:"fees=10,food=29",minor:"39",original:posting)
        let change=try other.edit(basis,journal:seed)
        var raw=try after.history.values.map { try JSONEncoder().encode($0) }
        raw.append(try JSONEncoder().encode(change))
        let fork=try EntityStream.replay(Array(raw.reversed())+raw,book:seed.bookID)
        XCTAssertEqual(fork.conflicts,[posting])
        XCTAssertEqual(fork.linked(posting),[posting,budget])
        XCTAssertEqual(fork.heads[budget]?.count,1)
        XCTAssertEqual(fork.values[budget]?.value,basis.values[budget]?.value)
        XCTAssertThrowsError(try fork.combine([posting:change.op_id],book:seed.bookID))
        let retained=try XCTUnwrap(after.values[budget]?.operation)
        let choice=try fork.combine([posting:change.op_id,budget:retained],book:seed.bookID)
        try fork.requireReviewedChoice(choice)
        raw.append(try JSONEncoder().encode(choice))
        let done=try EntityStream.replay(raw,book:seed.bookID)
        XCTAssertEqual(try EntityLedger(done).totals.knownAssets,145)
        let later=try EntityEntry.budget(done,book:seed.bookID,fields:["food","2024-02","positive","80","181","123"])
        raw.append(try JSONEncoder().encode(later))
        let advanced=try EntityStream.replay(raw,book:seed.bookID)
        XCTAssertEqual(try EntityLedger(advanced).totals.knownAssets,145)
        XCTAssertEqual(advanced.values[posting],done.values[posting])
    }

    private func checkBudgetVoid(_ local:FinanceService,access:ImportSendAccess,rotated:SymmetricKey,base:EntityStream) async throws {
        let basis=try await local.inspectEntities(access)
        let ledger=try EntityLedger(base)
        let tx=try XCTUnwrap(ledger.ledger.transactions.first {
            $0.business_date=="2024-03-02" && $0.entries.contains(where:{ $0.account=="fees" && $0.amount==9 }) &&
            $0.entries.contains(where:{ $0.account=="food" && $0.amount==29 })
        })
        let fields=["food","2024-02","positive","80","181","121"]
        let peer=try EntityEntry.budget(basis,book:seed.bookID,fields:Array(fields.dropLast())+["122"])
        let id=try XCTUnwrap(peer.affected_ids.first)
        let change=try await local.prepareSharedBudget(fields,cancel:tx.id,access:access,displayed:basis)
        let emitted=try await local.confirmEntity(change.ticket,access:access)
        let next=try await local.inspectEntities(access)
        XCTAssertEqual(next.history.count,184)
        XCTAssertEqual(try EntityLedger(next).totals.knownAssets,184)
        try checkCompetingAmount(basis,after:next,posting:tx.id,budget:id)
        let record=try FinanceRecord.seal(JSONEncoder().encode(peer),owner:"42",epoch:"1",version:"2",key:rotated)
        let page=FinanceInbox.Page(records:[.init(cursor:"188",deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)],
                                   nextCursor:"188",highWater:"188",hasMore:false)
        try await local.receivePage(scope:local.session.scope,after:"187",data:JSONEncoder().encode(page))
        let fork=try await local.inspectEntities(access)
        XCTAssertEqual(fork.history.count,185)
        XCTAssertEqual(fork.conflicts,[id])
        XCTAssertEqual(fork.linked(id),[id,tx.id])
        XCTAssertEqual(fork.values[tx.id]?.value,basis.values[tx.id]?.value)
        XCTAssertThrowsError(try fork.combine([id:peer.op_id],book:seed.bookID))
        let chosen=[id:peer.op_id,tx.id:try XCTUnwrap(next.values[tx.id]?.operation)]
        let pick=try await local.prepareCombined(chosen,displayed:fork,access:access)
        _=try await local.confirmEntity(pick.ticket,access:access)
        let settled=try await local.inspectEntities(access)
        XCTAssertEqual(settled.history.count,186)
        XCTAssertEqual(settled.values[id]?.value,peer.body.changes.first?[3])
        XCTAssertEqual(try EntityLedger(settled).totals.knownAssets,184)
        let records=try settled.history.values.map { try JSONEncoder().encode($0) }
        let replay=try EntityStream.replay(Array(records.reversed())+records,book:seed.bookID)
        XCTAssertEqual(replay.values,settled.values)
        if let destination=ProcessInfo.processInfo.environment["CONNOR_BUDGET_VOID_OUTPUT"] {
            try JSONEncoder().encode([emitted]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
        }
        print("Mixed budget and void passed")
    }

    private func checkConcurrentVoid(_ local:FinanceService,_ access:ImportSendAccess,original:String,ids:[String],
                                     before:EntityStream,after:EntityStream,key:SymmetricKey) async throws {
        let cancel=try EntityEntry(kind:.void,original:original).edit(before,journal:seed)
        let record=try FinanceRecord.seal(JSONEncoder().encode(cancel),owner:"42",epoch:"1",version:"2",key:key)
        let page=FinanceInbox.Page(records:[.init(cursor:"183",deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)],
                                   nextCursor:"183",highWater:"183",hasMore:false)
        try await local.receivePage(scope:local.session.scope,after:"182",data:JSONEncoder().encode(page))
        let blocked=try await local.inspectEntities(access)
        XCTAssertEqual(blocked.history.count,181)
        XCTAssertEqual(blocked.conflicts,[original])
        XCTAssertEqual(blocked.linked(original),Set(ids))
        let options=try XCTUnwrap(blocked.options[original])
        let labels=options.values.map { blocked.choiceDetail(original,candidate:$0) }
        XCTAssertTrue(labels.contains { $0.contains("其他设备") && $0.contains("bank +41") })
        XCTAssertTrue(labels.contains { $0.contains("本机") && $0.contains("fees +1") && $0.contains("bank -1") })
        var choices=[String:String]()
        for id in ids {
            XCTAssertEqual(blocked.values[id],before.values[id])
            choices[id]=id==original ? cancel.op_id : after.values[id]?.operation
        }
        XCTAssertThrowsError(try blocked.combine([original:cancel.op_id],book:seed.bookID))
        let backup=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let bytes=try await local.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
        let folder=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([bytes],material:backup.material,template:seed)
        try await lab.confirm(stage.token)
        let list=try await lab.decisionList()
        let review=try await lab.prepareLocalDecision(choices,displayed:list)
        try await lab.confirmLocal(review.token)
        try await lab.close()
        let restored=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let copied=try await restored.decisionList()
        XCTAssertEqual(try EntityLedger(copied.view).totals.knownAssets,108)
        let change=try fourCorrections(after,ids:ids)[2]
        let mixed=[change,EntityEntry(kind:.void,original:ids[1])]
        let bad=[change,EntityEntry(kind:.amend,original:ids[1])]
        XCTAssertThrowsError(try EntityEntry.amendTogether(bad,in:copied.view,journal:seed))
        let combined=try await restored.prepareLocalCorrections(mixed,displayed:copied)
        try await restored.confirmLocal(combined.token)
        do { _=try await restored.prepareLocalCorrections(mixed,displayed:copied); XCTFail() } catch {}
        try await restored.close()
        let saved=try WritableBranches(session:local.session,root:folder,master:master,book:seed.bookID)
        let reopened=try await saved.decisionList()
        XCTAssertEqual(try EntityLedger(reopened.view).totals.knownAssets,146)
        try await saved.close()
        let draft=try await local.prepareCombined(choices,displayed:blocked,access:access)
        _=try await local.confirmEntity(draft.ticket,access:access)
        let settled=try await local.inspectEntities(access)
        XCTAssertEqual(settled.history.count,182)
        XCTAssertTrue(settled.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(settled).totals.knownAssets,108)
        let next=try await local.prepareSharedCorrections(mixed,access:access,displayed:settled)
        _=try await local.confirmEntity(next.ticket,access:access)
        let updated=try await local.inspectEntities(access)
        XCTAssertEqual(updated.history.count,183)
        XCTAssertEqual(updated.values[ids[1]]?.operation,updated.values[ids[2]]?.operation)
        XCTAssertEqual(try EntityLedger(updated).totals.knownAssets,146)
        do { _=try await local.prepareSharedCorrections(mixed,access:access,displayed:settled); XCTFail() } catch {}
        for snapshot in [blocked,settled,updated] {
            let records=try snapshot.history.values.map { try JSONEncoder().encode($0) }
            for batch in [records,Array(records.reversed()),records+records] {
                let replay=try EntityStream.replay(batch,book:seed.bookID)
                XCTAssertEqual(replay.values,snapshot.values)
                XCTAssertEqual(replay.heads,snapshot.heads)
                XCTAssertEqual(replay.conflicts,snapshot.conflicts)
            }
        }
        print("Concurrent void and four linked corrections passed")
    }

    private func fourCorrections(_ view:EntityStream,ids:[String]) throws -> [EntityEntry] {
        XCTAssertEqual(ids.count,4)
        let ledger=try EntityLedger(view)
        return try ids.map { id in
            let row=try XCTUnwrap(ledger.ledger.transactions.first { $0.id==id })
            let parts=row.entries.dropLast().map { entry in
                entry.account+"="+String(entry.amount+(entry.account=="fees" ? 1:0))
            }.joined(separator:",")
            let funding=try XCTUnwrap(row.entries.last)
            return EntityEntry(kind:.amend,other:parts,minor:String(1-funding.amount),original:id)
        }
    }

    private func restoreWhileLinked(_ local:FinanceService, _ access:ImportSendAccess,
                                    picked:[String:String]) async throws {
        let backup=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let frozen=try await local.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:true)
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let before=try codec.readFrozen(frozen,material:backup.material)
        let origin=try service(at:root.appendingPathComponent(financeID()))
        let row=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",3800),Entry("bank",-3800)],
                            privateMerchant:"独立商户")
        let cmd=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,changes:[Revision(txID:row.id,parent:nil,replacement:row)])
        let pending=try await origin.preparePostingForSending(cmd,access:grant(origin))
        let op=try await origin.confirmFromNativeView(pending)
        let proof=Data("synthetic attachment".utf8)
        let doc=try await origin.prepareOriginal(proof)
        try await origin.confirmOriginal(doc.id)
        let draft=try await origin.beginLocalBackup(includingOriginals:true)
        let ordinary=try await origin.confirmLocalBackup(id:draft.id,reentered:draft.material)
        let path=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:local.session,root:path,master:master,book:seed.bookID)
        let stage=try await lab.prepareJoint(ordinary,material:draft.material,history:frozen,historyMaterial:backup.material)
        XCTAssertEqual(stage.summary.pendingOperations,[op])
        XCTAssertEqual(stage.summary.frozenCount,1)
        try await lab.confirm(stage.token)
        let list=try await lab.decisionList()
        let preview=try await lab.prepareLocalDecision(picked,displayed:list)
        try await lab.confirmLocal(preview.token)
        let active=try await lab.current()
        let export=try await active.beginLocalBackup(includingOriginals:true)
        let full=try await active.confirmLocalBackup(id:export.id,reentered:export.material)
        let other=try await lab.prepare(ordinary,material:draft.material)
        try await lab.confirm(other.token)
        let rollback=try await lab.prepareRollback(material:draft.material)
        try await lab.confirm(rollback.token)
        try await lab.close()
        let reopened=try WritableBranches(session:local.session,root:path,master:master,book:seed.bookID)
        let saved=try await reopened.decisionList()
        XCTAssertEqual(try EntityLedger(saved.view).totals.knownAssets,70)
        let repeatRestore=try await reopened.prepare(full,material:export.material)
        try await reopened.confirm(repeatRestore.token)
        let child=try await reopened.current()
        let state=try await child.snapshot()
        XCTAssertEqual(state.pendingSeal,[op])
        XCTAssertEqual(state.ledger.transactions.first?.privateMerchant,"独立商户")
        let bytes=try await child.readOriginal(doc.id)
        XCTAssertEqual(bytes,proof)
        let again=try await reopened.exportGraphs(material:export.material,includeFrozen:true)
        let restored=try codec.readFrozen(again,material:export.material)
        XCTAssertEqual(restored.packets,before.packets)
        XCTAssertEqual(restored.history.rows.count,before.history.rows.count+1)
        let unchanged=try await local.inspectEntities(access)
        XCTAssertEqual(unchanged.conflicts.count,1)
        try await reopened.close()
        print("Joint late restore passed")
    }

    private func verifyLateLink(_ batch:[FinanceInbox.Delivery], _ initial:EntityStream, _ selection:[String:String],
                                third:String, fourth:String,key:SymmetricKey) async throws {
        let cd=try EntityEntry.amendTogether([
            EntityEntry(kind:.amend,other:"fees=8,food=35",minor:"43",original:third),
            EntityEntry(kind:.amend,other:"fees=8,food=29",minor:"37",original:fourth)
        ],in:initial,journal:seed)
        let record=try FinanceRecord.seal(JSONEncoder().encode(cd),owner:"42",epoch:"1",version:"1",key:key)
        let late=FinanceInbox.Page(records:[.init(cursor:"171",deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)],
                                   nextCursor:"171",highWater:"171",hasMore:false)
        for confirmed in [false,true] {
            let local=try service(at:root.appendingPathComponent(financeID()))
            let access=ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                        enabled:true,version:1,keys:["1":key])
            for (from,to) in [(0,100),(100,170)] {
                let page=FinanceInbox.Page(records:Array(batch[from..<to]),nextCursor:String(to),highWater:"170",hasMore:to<170)
                try await local.receivePage(scope:local.session.scope,after:String(from),data:JSONEncoder().encode(page))
            }
            let view=try await local.inspectEntities(access)
            let review=try await local.prepareCombined(selection,displayed:view,access:access)
            if confirmed { _=try await local.confirmEntity(review.ticket,access:access) }
            try await local.receivePage(scope:local.session.scope,after:"170",data:JSONEncoder().encode(late))
            if !confirmed {
                do { _=try await local.confirmEntity(review.ticket,access:access);XCTFail() } catch {}
            }
            let updated=try await local.inspectEntities(access)
            XCTAssertEqual(updated.conflicts.count,confirmed ? 1:2)
            XCTAssertEqual(updated.linked(third),Set(selection.keys).union([fourth]))
            XCTAssertThrowsError(try updated.combine(selection,book:seed.bookID))
            var picked=selection
            if confirmed {
                let sibling=try XCTUnwrap(selection.keys.first { $0 != third })
                let decision=try XCTUnwrap(updated.heads[sibling]?.first)
                picked=selection.mapValues { _ in decision }
            }
            picked[fourth]=cd.op_id
            if confirmed { try await restoreWhileLinked(local,access,picked:picked) }
            let choice=try await local.prepareCombined(picked,displayed:updated,access:access)
            _=try await local.confirmEntity(choice.ticket,access:access)
            let result=try await local.inspectEntities(access)
            XCTAssertTrue(result.conflicts.isEmpty)
            XCTAssertEqual(try EntityLedger(result).totals.knownAssets,70)
            let outbox=try await local.inboxSnapshot()
            XCTAssertEqual(outbox.pendingEntities?[seed.bookID]?.count,confirmed ? 2:1)
            await local.lock()
        }
        print("Late linked posting passed")
    }

    private func verifySingleDivergence(_ prefix:[FinanceInbox.Delivery],_ initial:EntityStream,
                                        _ pair:EntityStream.Edit,_ first:String,_ key:SymmetricKey,third:String?=nil,fourth:String?=nil) async throws {
        let local=try service(at:root.appendingPathComponent(financeID()))
        let access=ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:1,keys:["1":key])
        let second=try XCTUnwrap(pair.affected_ids.first { $0 != first })
        let changed=EntityEntry(kind:.amend,other:"fees=8,food=30",minor:"38",original:third == nil ? first : second)
        let edit:EntityStream.Edit
        if let third {
            edit=try EntityEntry.amendTogether([changed,
                EntityEntry(kind:.amend,other:"fees=8,food=34",minor:"42",original:third)],in:initial,journal:seed)
        } else { edit=try changed.edit(initial,journal:seed) }
        let packet=try FinanceRecord.seal(JSONEncoder().encode(edit),owner:"42",epoch:"1",version:"1",key:key)
        var batch=prefix
        batch.append(.init(cursor:"170",deviceId:financeID(),recordId:packet.recordId,envelope:packet.envelope))
        for (from,to) in [(0,100),(100,170)] {
            let page=FinanceInbox.Page(records:Array(batch[from..<to]),nextCursor:String(to),highWater:"170",hasMore:to<170)
            try await local.receivePage(scope:local.session.scope,after:String(from),data:JSONEncoder().encode(page))
        }
        let view=try await local.inspectEntities(access)
        XCTAssertEqual(view.conflicts,[third == nil ? first : second])
        var selection=[first:edit.op_id,second:pair.op_id]
        if let third {
            XCTAssertThrowsError(try view.combine([first:pair.op_id,second:pair.op_id],book:seed.bookID))
            selection=[first:pair.op_id,second:edit.op_id,third:edit.op_id]
        } else { XCTAssertEqual(view.heads[second],[pair.op_id]) }
        XCTAssertEqual(view.linked(first),Set(selection.keys))
        XCTAssertThrowsError(try view.combine([first:edit.op_id],book:seed.bookID))
        let backup=try await local.beginReviewedBackup(includingOriginals:false,access:access)
        let bytes=try await local.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
        let lab=try WritableBranches(session:local.session,root:root.appendingPathComponent(financeID()),master:master,book:seed.bookID)
        let stage=try await lab.prepareGraphs([bytes],material:backup.material,template:seed)
        try await lab.confirm(stage.token)
        let list=try await lab.decisionList()
        let picked=try await lab.prepareLocalDecision(selection,displayed:list)
        try await lab.confirmLocal(picked.token)
        let post=try await lab.decisionList()
        XCTAssertTrue(post.view.conflicts.isEmpty)
        try await lab.close()
        let review=try await local.prepareCombined(selection,displayed:view,access:access)
        _=try await local.confirmEntity(review.ticket,access:access)
        let result=try await local.inspectEntities(access)
        XCTAssertTrue(result.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(result).totals.knownAssets,third == nil ? 71 : 67)
        for (id,operation) in selection {
            let chosen=try XCTUnwrap(view.options[id]?[operation])
            XCTAssertEqual(post.view.values[id]?.value,chosen.value)
            XCTAssertEqual(result.values[id]?.value,chosen.value)
        }
        let outbox=try await local.inboxSnapshot()
        XCTAssertEqual(outbox.pendingEntities?[seed.bookID]?.count,1)
        if let third,let fourth { try await verifyLateLink(batch,initial,selection,third:third,fourth:fourth,key:key) }
        print(third == nil ? "Single divergence passed" : "Transitive divergence passed")
    }

    func testMixedRecoveryWithTwoMonthsPendingImportAndOriginal() async throws {
        let host=try service(), access=grant(host)
        let batchID=try await confirm(host,access,count:2)
        let payment=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",500),Entry("bank",-500)])
        let order=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
                           changes:[Revision(txID:payment.id,parent:nil,replacement:payment)])
        let pending=try await host.preparePostingForSending(order,access:access)
        let pendingID=try await host.confirmFromNativeView(pending)
        let data=Data("synthetic mixed proof".utf8)
        let doc=try await host.prepareOriginal(data)
        try await host.confirmOriginal(doc.id)
        let setup=try await host.prepareSharedEntry(.init(kind:.setup),access:access)
        _=try await host.confirmEntity(setup.ticket,access:access)
        for amount in ["100","20"] {
            let change=try await host.prepareSharedEntry(.init(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:amount),access:access)
            _=try await host.confirmEntity(change.ticket,access:access)
            let month=try await host.prepareMonth("2024-02",access:access)
            try await host.confirmMonth(month.ticket,access:access)
        }
        let backup=try await host.beginReviewedBackup(includingOriginals:true,access:access)
        let archive=try await host.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let path=root.appendingPathComponent("mixed-recovery")
        func coordinator() throws -> WritableBranches {
            try WritableBranches(session:host.session,root:path,master:master,book:seed.bookID)
        }
        func verify(_ lab:WritableBranches,_ expected:Int64) async throws {
            let local=try await lab.current()
            let state=try await local.snapshot()
            XCTAssertEqual(try state.summary().expense,expected)
            XCTAssertEqual(state.pendingSeal,[pendingID])
            XCTAssertTrue(state.importBatches.contains { $0.id==batchID })
            let original=try await local.readOriginal(doc.id)
            XCTAssertEqual(original,data)
            let reports=try await lab.localMonths("2024-02")
            XCTAssertEqual(reports.map { $0.totals.expense },[100,120])
            let inbox=try await local.inboxSnapshot()
            XCTAssertNil(inbox.pendingEntities)
        }
        let lab=try coordinator()
        let first=try await lab.prepare(archive,material:backup.material)
        try await lab.confirm(first.token)
        try await verify(lab,700)
        let local=try await lab.current()
        let row=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",3800),Entry("bank",-3800)])
        let command=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
                             changes:[Revision(txID:row.id,parent:nil,replacement:row)])
        let preview=try await local.prepare(command)
        _=try await local.confirmFromNativeView(preview)
        let copy=try await local.beginLocalBackup(includingOriginals:true)
        let bytes=try await local.confirmLocalBackup(id:copy.id,reentered:copy.material)
        let second=try await lab.prepare(bytes,material:copy.material)
        try await lab.confirm(second.token)
        try await verify(lab,4500)
        let stale=try await lab.prepareRollback(material:backup.material)
        let target=path.appendingPathComponent(first.destination).appendingPathComponent("journal")
        let saved=try Data(contentsOf:target)
        do {
            try await lab.confirm(stale.token) { try Data("incomplete synthetic copy".utf8).write(to:target,options:.atomic) }
            XCTFail()
        } catch FinanceError.stale {}
        try saved.write(to:target,options:.atomic)
        try await verify(lab,4500)
        let back=try await lab.prepareRollback(material:backup.material)
        try await lab.confirm(back.token)
        try await lab.close()
        let reopened=try coordinator()
        try await verify(reopened,4500)
        let again=try await reopened.prepareRollback(material:copy.material)
        try await reopened.confirm(again.token)
        try await verify(reopened,4500)
        let untouched=try await host.snapshot()
        XCTAssertEqual(try untouched.summary().expense,700)
        try await reopened.close()
    }

    func testIsolatedPointerReplacementRevokesLiveHandleAndCannotReopen() async throws {
        let host=try service(),dir=root.appendingPathComponent("switch-check")
        let url=dir.appendingPathComponent("head")
        func coordinator() throws -> WritableBranches {
            try WritableBranches(session:host.session,root:dir,master:master,book:seed.bookID)
        }
        let draft=try await host.beginLocalBackup(includingOriginals:true)
        let raw=try await host.confirmLocalBackup(id:draft.id,reentered:draft.material)
        let branches=try coordinator()
        let first=try await branches.prepare(raw,material:draft.material)
        try await branches.confirm(first.token)
        let old=try Data(contentsOf:url)
        let newer=try await branches.prepare(raw,material:draft.material)
        try await branches.confirm(newer.token)
        let opened=try await branches.current()
        let latest=try Data(contentsOf:url)
        let ticket=try await branches.prepareRollback(material:draft.material)
        do {
            try await branches.confirm(ticket.token) { try old.write(to:url,options:.atomic) }
            XCTFail()
        } catch {}
        do { _=try await branches.current(); XCTFail() } catch {}
        do { _=try await opened.snapshot(); XCTFail() } catch {}
        try await branches.close()
        XCTAssertThrowsError(try coordinator())
        try latest.write(to:url,options:.atomic)
        let clean=try coordinator()
        _=try await clean.current()
        let retry=try await clean.prepareRollback(material:draft.material)
        do {
            try await clean.confirmSwitch(retry.token,beforePublish:{},afterWrite:{ throw FinanceError.denied })
            XCTFail()
        } catch FinanceError.denied {}
        try await clean.close()
        let interrupted=try coordinator()
        _=try await interrupted.current()
        let back=try await interrupted.prepareRollback(material:draft.material)
        XCTAssertEqual(back.destination,newer.destination)
        try await interrupted.close()
        try FileManager.default.removeItem(at:dir.appendingPathComponent("head-check"))
        XCTAssertThrowsError(try coordinator())
    }

    func testWritableBranchRecovery() async throws {
        let host = try service()
        let dir = root.appendingPathComponent("isolated")
        func coordinator() throws -> WritableBranches {
            try WritableBranches(session: host.session, root: dir, master: master, book: seed.bookID)
        }
        func add(_ local: FinanceService) async throws {
            let row = try Posting(id: financeID(), business_date: "2024-02-29", entries: [Entry("food", 3800), Entry("bank", -3800)])
            let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                                   changes: [Revision(txID: row.id, parent: nil, replacement: row)])
            let preview = try await local.prepare(command)
            _ = try await local.confirmFromNativeView(preview)
        }
        try await add(host)
        let data = Data("synthetic".utf8)
        let doc = try await host.prepareOriginal(data)
        try await host.confirmOriginal(doc.id)
        let backup = try await host.beginLocalBackup(includingOriginals: true)
        let raw = try await host.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let branches = try coordinator()
        XCTAssertThrowsError(try coordinator())
        let first = try await branches.prepare(raw, material: backup.material)
        try await branches.confirm(first.token)
        let a = try await branches.current()
        let original = try await a.readOriginal(doc.id)
        XCTAssertEqual(original, data)
        let stale = try await branches.prepare(raw, material: backup.material)
        try await add(a)
        do { try await branches.confirm(stale.token); XCTFail() } catch {}
        let fault = try await branches.prepare(raw, material: backup.material)
        do { try await branches.confirm(fault.token) { throw FinanceError.denied }; XCTFail() } catch {}
        try await add(a)
        let second = try await branches.prepare(raw, material: backup.material)
        try await branches.confirm(second.token)
        do { try await add(a); XCTFail() } catch {}
        try await branches.close()
        let fresh = try coordinator()
        let b = try await fresh.current()
        let after = try await b.snapshot()
        XCTAssertEqual(after.history.count, 1)
        do { _ = try await fresh.prepareRollback(material: "wrong"); XCTFail() } catch {}
        let rollback = try await fresh.prepareRollback(material: backup.material)
        XCTAssertEqual(rollback.summary.operationCount, 3)
        try await fresh.confirm(rollback.token)
        let c = try await fresh.current()
        try await add(c)
        let final = try await c.snapshot()
        XCTAssertEqual(final.history.count, 4)
        let third = try await fresh.prepare(raw, material: backup.material)
        try await fresh.confirm(third.token)
        try await fresh.close()
        let restarted = try coordinator()
        let history = try await restarted.historyIDs()
        XCTAssertEqual(history, [first.destination, second.destination])
        do { _ = try await restarted.prepareRollback(material: backup.material, destination: third.destination); XCTFail() } catch {}
        let selected = try await restarted.prepareRollback(material: backup.material, destination: second.destination)
        XCTAssertEqual(selected.summary.operationCount,1)
        try await restarted.confirm(selected.token)
        let again = try await restarted.prepareRollback(material: backup.material)
        XCTAssertEqual(again.destination, third.destination)
        try await restarted.confirm(again.token)
        let last = try await restarted.prepareRollback(material: backup.material, destination: first.destination)
        XCTAssertEqual(last.summary.operationCount,4)
        try await restarted.close()
    }

    func testAmendAndVoidSharedEntriesWithLiveRefund() async throws {
        let local = try service(), access = grant(local)
        @discardableResult func save(_ entry: EntityEntry) async throws -> String {
            let result = try await local.prepareSharedEntry(entry, access: access)
            let changed = result.after.values.first { result.before.values[$0.key] != $0.value }
            _ = try await local.confirmEntity(result.ticket, access: access)
            return try XCTUnwrap(changed?.key)
        }
        try await save(.init(kind: .setup))
        let id = try await save(.init(kind: .expense, date: "2024-02-29", funding: "bank", other: "food", minor: "100"))
        let refund = try await save(.init(kind: .refund, date: "2024-02-29", funding: "bank", other: "food", minor: "40", original: id))
        do { try await save(.init(kind: .amend, minor: "39", original: id)); XCTFail() } catch {}
        do { try await save(.init(kind: .void, original: id)); XCTFail() } catch {}
        try await save(.init(kind: .amend, minor: "120", original: id))
        try await save(.init(kind: .amend, minor: "50", original: refund))
        let reviewed = try EntityLedger(await local.inspectEntities(access))
        XCTAssertEqual(reviewed.totals.expense, 70)
        try await save(.init(kind: .void, original: refund))
        try await save(.init(kind: .void, original: id))
        let final = try EntityLedger(await local.inspectEntities(access))
        XCTAssertTrue(final.ledger.transactions.isEmpty)
        do { try await save(.init(kind: .void, original: id)); XCTFail() } catch {}
    }

    func testProtectedInvestmentBranch() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_POSITION_PATH"],env["CONNOR_POSITION_EXPORT"]==nil else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        let file=URL(fileURLWithPath:path).appendingPathComponent("base.json")
        let rows=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
        let host=try service()
        let access=ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:1,keys:["1":key])
        let deliveries=rows.reversed().enumerated().map { i,r in
            FinanceInbox.Delivery(cursor:String(i+1),deviceId:financeID(),recordId:r.recordId,envelope:r.envelope)
        }
        let page=FinanceInbox.Page(records:deliveries,nextCursor:"4",highWater:"4",hasMore:false)
        try await host.receivePage(scope:host.session.scope,after:"0",data:JSONEncoder().encode(page))
        let current=try await host.inspectEntities(access)
        let quote=["bank","fund","0","2024-02-29","quote","0","1200","0","manual"]
        let preview=try await host.prepareSharedPosition(quote,access:access,displayed:current)
        _=try await host.confirmEntity(preview.ticket,access:access)
        let backup=try await host.beginReviewedBackup(includingOriginals:true,access:access)
        let archive=try await host.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let lab=try WritableBranches(session:host.session,root:root.appendingPathComponent("position"),master:master,book:seed.bookID)
        let stage=try await lab.prepare(archive,material:backup.material)
        try await lab.confirm(stage.token)
        var later=quote
        later[3]="2024-03-01"
        later[6]="1300"
        let change=try await lab.prepareLocalPosition(later)
        try await lab.confirmLocal(change.token)
        let revised=try await lab.localSummary()
        XCTAssertTrue(revised.contains("市值 7800"))
        let original=try await host.inspectEntities(access)
        XCTAssertTrue(try EntityLedger(original).positionSummary.contains("市值 7200"))
        let sale = try EntityPosition.preview(original,["bank","fund","0","2024-03-01","sell","1","1500","0","manual"])
        var afterSale=original
        let row=sale.body.changes[0]
        afterSale.values[row[0]] = .init(kind:"position",value:row[3],operation:sale.op_id)
        XCTAssertTrue(try afterSale.month("2024-01").positions.isEmpty)
        XCTAssertTrue(try afterSale.month("2024-02").positions.contains("市值 7200 · 未实现 1080"))
        let march=try afterSale.month("2024-03").positions
        XCTAssertTrue(march.contains("数量 5"))
        XCTAssertTrue(march.contains("缺少当日报价"))
        try await lab.close()
    }

    func testLiveAndRecoveredDueStayIndependent() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_DUE_PATH"],env["CONNOR_DUE_EXPORT"]==nil else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        let file=URL(fileURLWithPath:path).appendingPathComponent("base.json")
        let rows=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
        let host=try service()
        let access=ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                    enabled:true,version:1,keys:["1":key])
        let deliveries=rows.reversed().enumerated().map { i,r in
            FinanceInbox.Delivery(cursor:String(i+1),deviceId:financeID(),recordId:r.recordId,envelope:r.envelope)
        }
        let page=FinanceInbox.Page(records:deliveries,nextCursor:"8",highWater:"8",hasMore:false)
        try await host.receivePage(scope:host.session.scope,after:"0",data:JSONEncoder().encode(page))
        let current=try await host.inspectEntities(access)
        let fields=["rent","2024-02","31","120"]
        let preview=try await host.prepareSharedDue(fields+["skip"],access:access,displayed:current)
        _=try await host.confirmEntity(preview.ticket,access:access)
        let backup=try await host.beginReviewedBackup(includingOriginals:true,access:access)
        let archive=try await host.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let lab=try WritableBranches(session:host.session,root:root.appendingPathComponent("due"),master:master,book:seed.bookID)
        let stage=try await lab.prepare(archive,material:backup.material)
        try await lab.confirm(stage.token)
        let change=try await lab.prepareLocalDue(fields+["delay","2024-03-01"])
        try await lab.confirmLocal(change.token)
        let revised=try await lab.localSummary()
        XCTAssertTrue(revised.contains("延期待付"))
        let original=try await host.inspectEntities(access)
        XCTAssertTrue(try EntityLedger(original).dueSummary.contains("已跳过"))
        try await lab.close()
    }

    func testRestoreMultiAuthorClaimWithoutSender() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CONNOR_CLAIM_PATH"], env["CONNOR_CLAIM_EXPORT"] == nil else { return }
        let key = SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ writer:String) throws -> [FinanceRecord] {
            let file = URL(fileURLWithPath:path).appendingPathComponent(writer+".json")
            return try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
        }
        let rows = try load("base")
        let peers = try ["windows","android","harmony","linux","mac","ios"].flatMap(load)
        func edit(_ record:FinanceRecord) throws -> EntityStream.Edit {
            try EntityStream.parse(record.open(owner:"42",epoch:"1",key:key),book:seed.bookID)
        }
        let advance = try edit(rows[1]).affected_ids[0]
        let pay = try edit(rows[3]).affected_ids[0]
        let host = try service()
        let permission = ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                          enabled:true,version:1,keys:["1":key])
        let frames = peers + Array(rows.reversed())
        let deliveries = frames.enumerated().map { i, record in
            FinanceInbox.Delivery(cursor:String(i+1),deviceId:financeID(),recordId:record.recordId,envelope:record.envelope)
        }
        let page = FinanceInbox.Page(records:deliveries,nextCursor:"13",highWater:"13",hasMore:false)
        try await host.receivePage(scope:host.session.scope,after:"0",data:JSONEncoder().encode(page))
        let backup = try await host.beginReviewedBackup(includingOriginals:true,access:permission)
        let archive = try await host.confirmLocalBackup(id:backup.id,reentered:backup.material)
        let lab = try WritableBranches(session:host.session,root:root.appendingPathComponent("claim"),master:master,book:seed.bookID)
        let stage = try await lab.prepare(archive,material:backup.material)
        try await lab.confirm(stage.token)
        let first = try edit(peers[0])
        let choice = try await lab.prepareLocalDecision([first.affected_ids[0]:first.op_id])
        try await lab.confirmLocal(choice.token)
        let remove = try await lab.prepareLocalClaim(advance,payments:nil)
        try await lab.confirmLocal(remove.token)
        let restore = try await lab.prepareLocalClaim(advance,payments:[pay])
        try await lab.confirmLocal(restore.token)
        let child = try await lab.current()
        let packet = try await child.beginLocalBackup(includingOriginals:true)
        XCTAssertEqual(packet.preview.frozenCount,0)
        let data = try await child.confirmLocalBackup(id:packet.id,reentered:packet.material)
        let copy = try await lab.prepare(data,material:packet.material)
        try await lab.confirm(copy.token)
        let detail = try await lab.localSummary()
        XCTAssertTrue(detail.contains("待收 30000"))
        let stillOpen = try await host.inspectEntities(permission)
        XCTAssertEqual(stillOpen.conflicts.count,1)
        try await lab.close()
    }

    func testMaximumLinkedVoteSurvivesEncryptionAndRejectsAnExtraMember() throws {
        let book=seed.bookID
        let empty=try EntityStream.replay([],book:book)
        let first=try EntityEntry(kind:.setup).edit(empty,journal:seed)
        var raw=[try JSONEncoder().encode(first)]
        let start=try EntityStream.replay(raw,book:book)
        func plan(_ value:Int)->[String] { ["food","2024-02","none","80",String(value)] }
        let budget=try EntityEntry.budget(start,book:book,fields:plan(100))
        let key=budget.affected_ids[0]
        raw.append(try JSONEncoder().encode(budget))
        var ids=[String]()
        for _ in 0..<4096 {
            let row=try EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"1").edit(start,journal:seed)
            ids.append(row.affected_ids[0])
            raw.append(try JSONEncoder().encode(row))
        }
        let base=try EntityStream.replay(raw,book:book)
        var chosen=[String:String]()
        for i in 0..<65 {
            let group=ids[(i*63)..<((i+1)*63)]
            let edit=try EntityEntry.revisedBudget(base,journal:seed,fields:plan(200+i),cancel:group.joined(separator:","))
            for id in edit.affected_ids { chosen[id]=edit.op_id }
            raw.append(try JSONEncoder().encode(edit))
        }
        let view=try EntityStream.replay(raw,book:book)
        XCTAssertEqual(view.linked(key).count,4096)
        XCTAssertEqual(view.heads[key]?.count,65)
        let vote=try view.combine(chosen,book:book)
        try view.requireReviewedChoice(vote)
        let secret=SymmetricKey(size:.bits256)
        let data=try JSONEncoder().encode(vote)
        let sealed=try FinanceRecord.seal(data,owner:"42",epoch:"1",version:"2",key:secret)
        let packet=try sealed.open(owner:"42",epoch:"1",key:secret)
        XCTAssertEqual(data,packet)
        let done=try EntityStream.replay([packet]+Array(raw.reversed()),book:book)
        XCTAssertTrue(done.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(done).ledger.transactions.count,1)
        let extra=try EntityEntry.revisedBudget(base,journal:seed,fields:plan(9999),cancel:ids[4095])
        raw.append(try JSONEncoder().encode(extra))
        let blocked=try EntityStream.replay(raw,book:book)
        XCTAssertEqual(blocked.linked(key).count,4097)
        XCTAssertThrowsError(try blocked.combine(chosen,book:book))
        chosen[ids[4095]]=extra.op_id
        XCTAssertThrowsError(try blocked.combine(chosen,book:book))
    }

    func testAliasOnlyLinksDoNotCreateNewPaymentClaimOrProof() throws {
        let book=seed.bookID
        var packets=[Data]()
        func read() throws -> EntityStream { try EntityStream.replay(Array(packets.reversed()),book:book) }
        func add(_ edit:EntityStream.Edit) throws { packets.append(try JSONEncoder().encode(edit)) }
        try add(EntityEntry(kind:.setup).edit(read(),journal:seed))
        var payment=try EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"30").edit(read(),journal:seed)
        payment.op_id="ffffffff-ffff-4fff-8fff-fffffffffff1"
        try add(payment)
        var advance=try EntityEntry(kind:.transfer,date:"2024-02-29",funding:"bank",other:"cash",minor:"50").edit(read(),journal:seed)
        advance.op_id="ffffffff-ffff-4fff-8fff-fffffffffff2"
        try add(advance)
        let id=payment.affected_ids[0],claim=advance.affected_ids[0],proof=Data([1,2,3])
        let terms=["rent","2024-02","29","30"]
        try add(EntityDue.revise(read(),terms+["open"]))
        try add(EntityDue.revise(read(),terms+["paid",id]))
        try add(EntityProof.change(read(),id,bytes:proof))
        try add(EntityLedger.link(read(),advance:claim,repayments:[]))
        payment.op_id="00000000-0000-4000-8000-000000000001"
        advance.op_id="00000000-0000-4000-8000-000000000002"
        try add(payment)
        try add(advance)
        let current=try read()
        let ledger=try EntityLedger(current)
        XCTAssertEqual(ledger.dues.values.first?.suspended,false)
        XCTAssertEqual(ledger.proofs.values.first?.stale,false)
        XCTAssertNotNil(ledger.claims[claim])
        XCTAssertThrowsError(try EntityDue.revise(current,terms+["paid",id]))
        XCTAssertThrowsError(try EntityProof.change(current,id,bytes:proof))
        XCTAssertThrowsError(try EntityLedger.link(current,advance:claim,repayments:[]))
        XCTAssertNoThrow(try EntityLedger.link(current,advance:claim,repayments:nil))
    }

    func testSavingAliasesPreserveReservationOnlyWithoutNewActivity() throws {
        let book=seed.bookID
        var packets=[Data]()
        func read() throws -> EntityStream { try EntityStream.replay(Array(packets.reversed()),book:book) }
        func add(_ edit:EntityStream.Edit) throws { packets.append(try JSONEncoder().encode(edit)) }
        try add(EntityEntry(kind:.setup).edit(read(),journal:seed))
        var income=try EntityEntry(kind:.income,date:"2024-02-29",funding:"bank",other:"salary",minor:"330").edit(read(),journal:seed)
        income.op_id="ffffffff-ffff-4fff-8fff-ffffffffffff"
        try add(income)
        try add(EntitySaving.revise(read(),"bank","330",["reserve","100"]))
        income.op_id="00000000-0000-4000-8000-000000000001"
        try add(income)
        XCTAssertEqual(try EntityLedger(read()).savings["bank"]?.suspended,false)
        XCTAssertThrowsError(try EntitySaving.revise(read(),"bank","330",["reserve","100"]))
        XCTAssertNoThrow(try EntitySaving.revise(read(),"bank","330",["reserve","110"]))
        try add(EntityEntry(kind:.expense,date:"2024-03-01",funding:"bank",other:"food",minor:"1").edit(read(),journal:seed))
        try add(EntityEntry(kind:.income,date:"2024-03-01",funding:"bank",other:"salary",minor:"1").edit(read(),journal:seed))
        XCTAssertEqual(try EntityLedger(read()).savings["bank"]?.suspended,true)
    }

    func testLargestChartDecisionReopensUnderTheEnvelopeLimit() async throws {
        let book=seed.bookID
        let setup=try EntityEntry(kind:.setup).edit(EntityStream.replay([],book:book),journal:seed)
        let first=try JSONEncoder().encode(setup)
        let start=try EntityStream.replay([first],book:book)
        var raw=[first],codes=[String]()
        for n in 0..<4096 {
            let code="c"+String(n)
            codes.append(code)
            let entry=EntityEntry(kind:.expenseClass,funding:code,other:code)
            raw.append(try JSONEncoder().encode(entry.edit(start,journal:seed)))
        }
        let chart=try EntityStream.replay(raw,book:book)
        var choices=[String:String]()
        for n in 0..<65 {
            let names=([codes[0]]+Array(codes[(1+n*63)..<(64+n*63)])).map { [$0,"n"+String(n)+$0] }
            let edit=try EntityEntry.rename(chart,book:book,names:names)
            for id in edit.affected_ids { choices[id]=edit.op_id }
            raw.append(try JSONEncoder().encode(edit))
        }
        let fork=try EntityStream.replay(raw,book:book)
        let firstID=try XCTUnwrap(fork.conflicts.first)
        XCTAssertEqual(fork.linked(firstID).count,4096)
        let vote=try fork.combine(choices,book:book)
        let secret=SymmetricKey(size:.bits256)
        let data=try JSONEncoder().encode(vote)
        let sealed=try FinanceRecord.seal(data,owner:"42",epoch:"1",version:"2",key:secret)
        let opened=try sealed.open(owner:"42",epoch:"1",key:secret)
        let resolved=try EntityStream.replay([opened]+Array(raw.reversed()),book:book)
        XCTAssertTrue(resolved.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(resolved).names["c0"],"n64c0")
        let firstPage=try resolved.auditPage(vote.op_id,1)
        XCTAssertTrue(firstPage.contains("本操作第 1 至 32 项"))
        XCTAssertFalse(firstPage.contains(vote.affected_ids[4095]))
        let lastPage=try resolved.auditPage(vote.op_id,128)
        XCTAssertTrue(lastPage.contains(vote.affected_ids[4095]))
        XCTAssertTrue(lastPage.contains("与裁决值相同的父版本"))
        XCTAssertThrowsError(try resolved.auditPage(vote.op_id,129))
        let host=try service()
        let directory=root.appendingPathComponent(financeID())
        let codec=EntityArchive(owner:"42",epoch:"1",book:book)
        let key=Data(repeating:33,count:32).base64EncodedString()
        func mount() throws -> WritableBranches {
            try WritableBranches(session:host.session,root:directory,master:master,book:book)
        }
        let lab=try mount()
        for rows in [raw,raw+[opened]] {
            let backup=try codec.seal(rows,material:key)
            let review=try await lab.prepareGraphs([backup],material:key,template:seed)
            try await lab.confirm(review.token)
        }
        let write=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"c0",minor:"25"))
        try await lab.confirmLocal(write.token)
        try await lab.close()
        let reopened=try mount()
        let updated=try await reopened.exportGraphs(material:key)
        let edited=try EntityStream.replay(codec.open(updated,material:key),book:book)
        XCTAssertEqual(try EntityLedger(edited).totals.expense,25)
        XCTAssertEqual(try EntityLedger(edited).names["c0"],"n64c0")
        let back=try await reopened.prepareRollback(material:key)
        try await reopened.confirm(back.token)
        let original=try await reopened.exportGraphs(material:key)
        let restored=try EntityStream.replay(codec.open(original,material:key),book:book)
        XCTAssertEqual(restored.conflicts,fork.conflicts)
        XCTAssertEqual(restored.linked(firstID).count,4096)
        XCTAssertEqual(Set(try codec.open(original,material:key)),Set(raw))
        XCTAssertThrowsError(try EntityLedger(restored))
        try await reopened.close()
    }

    func testWideChartDecisionsBindBothGroups() throws {
        let book=seed.bookID
        func encode(_ e:EntityStream.Edit) throws -> Data { try JSONEncoder().encode(e) }
        let setup=try EntityEntry(kind:.setup).edit(EntityStream.replay([],book:book),journal:seed)
        let first=try encode(setup)
        let start=try EntityStream.replay([first],book:book)
        var raw=[first],codes=[String]()
        for n in 0..<127 {
            let code="c"+String(n)
            codes.append(code)
            let entry=EntityEntry(kind:.expenseClass,funding:code,other:code)
            raw.append(try encode(entry.edit(start,journal:seed)))
        }
        let chart=try EntityStream.replay(raw,book:book)
        func names(_ codes:ArraySlice<String>,_ prefix:String) throws -> EntityStream.Edit {
            try EntityEntry.rename(chart,book:book,names:codes.map { [$0,prefix+$0] })
        }
        XCTAssertThrowsError(try names(codes.prefix(65),"x"))
        let left=try names(codes.prefix(64),"a")
        for count in [65,127] {
            let right=try names(codes[(count-64)..<count],"b")
            let rows=try raw+[encode(left),encode(right)]
            let fork=try EntityStream.replay(Array(rows.reversed()),book:book)
            let id=try XCTUnwrap(fork.conflicts.first)
            XCTAssertEqual(fork.linked(id).count,count)
            var choices=Dictionary(uniqueKeysWithValues:left.affected_ids.map { ($0,left.op_id) })
            XCTAssertThrowsError(try fork.combine(choices,book:book))
            for item in right.affected_ids { choices[item]=right.op_id }
            let vote=try fork.combine(choices,book:book)
            let done=try EntityStream.replay([encode(vote)]+rows,book:book)
            XCTAssertTrue(done.conflicts.isEmpty)
            XCTAssertEqual(try EntityLedger(done).names["c63"],"bc63")
        }
    }

    func testJointChartRenameRequiresEveryAffectedAccountAndCategory() throws {
        let book=seed.bookID
        func encode(_ e:EntityStream.Edit) throws -> Data { try JSONEncoder().encode(e) }
        let setup=try EntityEntry(kind:.setup).edit(EntityStream.replay([],book:book),journal:seed)
        let first=try encode(setup)
        let chart=try EntityStream.replay([first],book:book)
        let names="bank,工资卡\nfood,餐费"
        let edit=try EntityEntry.rename(chart,book:book,text:names)
        XCTAssertEqual(edit.parents,[setup.op_id])
        XCTAssertTrue(edit.dependencies.isEmpty)
        let payment=try EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"30").edit(chart,journal:seed)
        let rows=(edit.body.changes+payment.body.changes).sorted { $0[0]<$1[0] }
        let mixed=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:rows.map { $0[0] },parents:edit.parents,dependencies:[],body:.init(changes:rows))
        XCTAssertThrowsError(try EntityStream.replay([first,encode(mixed)],book:book))
        let changed=try EntityStream.replay([first,encode(edit)],book:book)
        XCTAssertThrowsError(try EntityEntry.rename(changed,book:book,text:names))
        XCTAssertThrowsError(try EntityEntry.rename(chart,book:book,text:"bank,主卡\nbank,生活卡"))
        let again=try EntityEntry.rename(changed,book:book,text:"bank,主卡\nfood,聚餐")
        XCTAssertEqual(again.dependencies,[setup.op_id])
        var crossed=again.body.changes
        crossed[0][2]=setup.op_id
        let stale=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:again.affected_ids,parents:[setup.op_id,edit.op_id].sorted(),dependencies:[],body:.init(changes:crossed))
        XCTAssertThrowsError(try EntityStream.replay([first,encode(edit),encode(stale)],book:book))
        let next=try EntityStream.replay([encode(again),first,encode(edit)],book:book)
        XCTAssertEqual(try EntityLedger(next).names["food"],"聚餐")
        let rival=try EntityEntry(kind:.expenseClass,funding:"food",other:"伙食").edit(chart,journal:seed)
        let inputs=try [setup,edit,rival].map(encode)
        let fork=try EntityStream.replay(inputs,book:book)
        let food=rival.affected_ids[0]
        let bank=try XCTUnwrap(edit.affected_ids.first(where:{ $0 != food }))
        XCTAssertEqual(fork.linked(food),[bank,food])
        XCTAssertThrowsError(try fork.combine([food:rival.op_id],book:book))
        let vote=try fork.combine([food:rival.op_id,bank:edit.op_id],book:book)
        let result=try EntityStream.replay([encode(vote)]+inputs,book:book)
        XCTAssertEqual(try EntityLedger(result).names["bank"],"工资卡")
        XCTAssertEqual(try EntityLedger(result).names["food"],"伙食")
        let other=try EntityEntry.rename(chart,book:book,text:"bank,副卡\nfood,午饭")
        let both=try EntityStream.replay([first,encode(edit),encode(other)],book:book)
        XCTAssertThrowsError(try both.combine([bank:edit.op_id,food:other.op_id],book:book))
    }

    func testBudgetGroupFreezesBothPlansAndRequiresCompleteChoice() throws {
        let book=seed.bookID
        func encode(_ edit:EntityStream.Edit) throws -> Data { try JSONEncoder().encode(edit) }
        let setup=try EntityEntry(kind:.setup).edit(EntityStream.replay([],book:book),journal:seed)
        let start=try EntityStream.replay([encode(setup)],book:book)
        let renamed=try EntityEntry(kind:.expenseClass,funding:"food",other:"餐费").edit(start,journal:seed)
        let ready=try EntityStream.replay([encode(renamed),encode(setup)],book:book)
        let total=try EntityEntry.budget(ready,book:book,fields:["*","2024-02","none","80","200"])
        let food=try EntityEntry.budget(ready,book:book,fields:["food","2024-02","none","80","100"])
        let inputs=try [setup,renamed,total,food].map(encode)
        let view=try EntityStream.replay(inputs,book:book)
        let plans=try EntityEntry.plans("*,2024-02,positive,80,210,200\nfood,2024-02,none,75,110")
        let edit=try EntityEntry.reviseBudgets(view,book:book,plans:plans)
        XCTAssertEqual(edit.dependencies.count,2)
        var packet=try XCTUnwrap(JSONSerialization.jsonObject(with:encode(edit)) as? [String:Any])
        packet["dependencies"]=[setup.op_id]
        let stale=try JSONSerialization.data(withJSONObject:packet)
        XCTAssertThrowsError(try EntityStream.replay(inputs+[stale],book:book))
        let later=try EntityEntry(kind:.expenseClass,funding:"food",other:"新餐费").edit(view,journal:seed)
        XCTAssertTrue(try EntityStream.replay(inputs+[encode(later),encode(edit)],book:book).conflicts.isEmpty)
        XCTAssertThrowsError(try EntityEntry.reviseBudgets(view,book:book,plans:[plans[0],plans[0]]))
        let next=try EntityStream.replay([encode(edit)]+inputs,book:book)
        XCTAssertThrowsError(try EntityEntry.reviseBudgets(next,book:book,plans:plans))
        let laterPlans=try EntityEntry.plans("*,2024-02,none,80,240\nfood,2024-02,none,75,130")
        let update=try EntityEntry.reviseBudgets(next,book:book,plans:laterPlans)
        var crossed=update.body.changes
        crossed[0][2]=edit.body.changes[0][2]
        let bad=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:update.affected_ids,parents:crossed.map { $0[2] }.sorted(),dependencies:update.dependencies,body:.init(changes:crossed))
        XCTAssertThrowsError(try EntityStream.replay(inputs+[encode(edit),encode(bad)],book:book))
        let other=try EntityEntry.budget(view,book:book,fields:["food","2024-02","none","80","120"])
        let both=try inputs+[encode(edit),encode(other)]
        let conflict=try EntityStream.replay(both,book:book)
        let first=total.affected_ids[0],second=food.affected_ids[0]
        XCTAssertEqual(conflict.linked(second),[first,second])
        XCTAssertEqual(conflict.values[first]?.operation,total.op_id)
        XCTAssertThrowsError(try conflict.combine([second:other.op_id],book:book))
        let pick=try conflict.combine([first:edit.op_id,second:other.op_id],book:book)
        let done=try EntityStream.replay([encode(pick)]+Array(both.reversed()),book:book)
        XCTAssertTrue(done.conflicts.isEmpty)
        XCTAssertEqual(try EntityLedger(done).budgets.count,2)
    }

    func testOrdinaryAndSplitExpensesShareOneCorrection() throws {
        let book=seed.bookID
        func encode(_ edit:EntityStream.Edit) throws -> Data { try JSONEncoder().encode(edit) }
        let setup=try EntityEntry(kind:.setup).edit(EntityStream.replay([],book:book),journal:seed)
        let start=try EntityStream.replay([encode(setup)],book:book)
        let fees=try EntityEntry(kind:.expenseClass,funding:"fees",other:"费用").edit(start,journal:seed)
        let ready=try EntityStream.replay([encode(fees),encode(setup)],book:book)
        func expense(_ other:String) throws -> EntityStream.Edit {
            try EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:other,minor:"20").edit(ready,journal:seed)
        }
        let a=try expense("food"),b=try expense("fees=10,food=10"),c=try expense("fees")
        let inputs=try [setup,fees,a,b,c].map(encode)
        let view=try EntityStream.replay(inputs,book:book)
        let first=EntityEntry(kind:.amend,other:"fees=11,food=10",minor:"21",original:a.affected_ids[0])
        var second=EntityEntry(kind:.amend,other:"food=22",minor:"22",original:b.affected_ids[0])
        let third=EntityEntry(kind:.void,original:c.affected_ids[0])
        let edit=try EntityEntry.amendTogether([first,second,third],in:view,journal:seed)
        let result=try EntityStream.replay([encode(edit)]+Array(inputs.reversed())+[encode(edit)],book:book)
        XCTAssertEqual(try EntityLedger(result).ledger.transactions.count,2)
        XCTAssertEqual(result.heads[a.affected_ids[0]],[edit.op_id])
        XCTAssertEqual(result.heads[b.affected_ids[0]],[edit.op_id])
        second.other="food=21"
        XCTAssertThrowsError(try EntityEntry.amendTogether([first,second],in:view,journal:seed))
        second.other="salary=22"
        XCTAssertThrowsError(try EntityEntry.amendTogether([first,second],in:view,journal:seed))
    }

    func testWideResolutionDoesNotAllowWideWrites() throws {
        let book=seed.bookID
        let empty=try EntityStream.replay([],book:book)
        let setup=try EntityEntry(kind:.setup).edit(empty,journal:seed)
        let first=try JSONEncoder().encode(setup)
        let start=try EntityStream.replay([first],book:book)
        func plan(_ limit:String)->[String] { ["food","2024-02","none","80",limit] }
        let budget=try EntityEntry.budget(start,book:book,fields:plan("100"))
        let key=try XCTUnwrap(budget.affected_ids.first)
        var raw=[first,try JSONEncoder().encode(budget)]
        var ids=[String]()
        for _ in 0..<126 {
            let row=try EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"1").edit(start,journal:seed)
            ids.append(row.affected_ids[0])
            raw.append(try JSONEncoder().encode(row))
        }
        let basis=try EntityStream.replay(raw,book:book)
        func cancel(_ items:ArraySlice<String>,_ limit:String) throws -> EntityStream.Edit {
            try EntityEntry.revisedBudget(basis,journal:seed,fields:plan(limit),cancel:items.joined(separator:","))
        }
        XCTAssertThrowsError(try cancel(ids.prefix(64),"111"))
        let left=try cancel(ids.prefix(63),"111")
        for n in [1,63] {
            let right=try cancel(ids.suffix(n),"112")
            let fork=try raw+[JSONEncoder().encode(left),JSONEncoder().encode(right)]
            let view=try EntityStream.replay(fork,book:book)
            XCTAssertEqual(view.conflicts,[key])
            XCTAssertEqual(view.linked(key).count,64+n)
            var selected=Dictionary(uniqueKeysWithValues:left.affected_ids.map { ($0,left.op_id) })
            XCTAssertThrowsError(try view.combine(selected,book:book))
            for id in right.affected_ids { selected[id]=right.op_id }
            let vote=try view.combine(selected,book:book)
            try view.requireReviewedChoice(vote)
            let packet=try JSONEncoder().encode(vote)
            let done=try EntityStream.replay([packet]+Array(fork.reversed())+[packet],book:book)
            XCTAssertTrue(done.conflicts.isEmpty)
            XCTAssertEqual(try EntityLedger(done).ledger.transactions.count,63-n)
            func revise(_ parent:EntityStream.Edit,_ limit:String) throws -> EntityStream.Edit {
                let prior=try EntityStream.replay(raw+[JSONEncoder().encode(parent)],book:book)
                return try EntityEntry.budget(prior,book:book,fields:plan(limit))
            }
            let l=try revise(left,"211"),r=try revise(right,"212")
            let later=try fork+[JSONEncoder().encode(l),JSONEncoder().encode(r)]
            let advanced=try EntityStream.replay(later,book:book)
            XCTAssertEqual(advanced.linked(key).count,64+n)
            selected[key]=l.op_id
            let adjusted=try advanced.combine(selected,book:book)
            let incomplete=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:adjusted.op_id,
                command_id:adjusted.command_id,kind:adjusted.kind,affected_ids:[key],parents:[l.op_id,r.op_id].sorted(),
                dependencies:[],body:.init(changes:adjusted.body.changes.filter { $0[0]==key }))
            let partial=try JSONEncoder().encode(incomplete)
            _=try EntityStream.parse(partial,book:book)
            XCTAssertThrowsError(try EntityStream.replay([partial]+later,book:book))
            XCTAssertTrue(try EntityStream.replay([JSONEncoder().encode(adjusted)]+later,book:book).conflicts.isEmpty)
            for keep in [Set([key]),Set(left.affected_ids)] {
                let clipped=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:vote.op_id,
                    command_id:vote.command_id,kind:vote.kind,affected_ids:keep.sorted(),parents:vote.parents,
                    dependencies:[],body:.init(changes:vote.body.changes.filter { keep.contains($0[0]) }))
                let shortened=try JSONEncoder().encode(clipped)
                _=try EntityStream.parse(shortened,book:book)
                XCTAssertThrowsError(try EntityStream.replay([shortened]+fork,book:book))
            }
            var changed=vote.body.changes
            let i=try XCTUnwrap(changed.firstIndex { $0[1]=="posting" })
            changed[i][3]=try XCTUnwrap(basis.values[changed[i][0]]?.value)
            let forged=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:vote.op_id,
                command_id:vote.command_id,kind:vote.kind,affected_ids:vote.affected_ids,parents:vote.parents,
                dependencies:[],body:.init(changes:changed))
            XCTAssertThrowsError(try EntityStream.replay(fork+[JSONEncoder().encode(forged)],book:book))
        }
    }

    func testVerifiedMonthlyTrial() throws {
        var changes = [Data]()
        func state() throws -> EntityStream { try EntityStream.replay(changes,book:seed.bookID) }
        func append(_ input:EntityEntry) throws {
            let edit = try input.edit(state(),journal:seed)
            changes.append(try JSONEncoder().encode(edit))
        }
        try append(EntityEntry(kind:.setup))
        for (account,amount) in [("bank","700000"),("cash","300000")] {
            try append(EntityEntry(kind:.income,date:"2024-02-29",funding:account,other:"salary",minor:amount))
        }
        let report = try state().month("2024-02")
        let trial = try report.trial("bank=700000,cash=300000",income:"300000",expense:"500000",paid:"0")
        XCTAssertEqual(trial.balances[4],0)
        XCTAssertEqual(trial.firstShortfall,6)
        XCTAssertEqual(try report.trial("bank=700000,cash=300000",income:"300000",expense:"500000",paid:"10000").balances[0],810000)
        func due(_ fields:[String]) throws {
            let next = try EntityDue.revise(state(),fields)
            changes.append(try JSONEncoder().encode(next))
        }
        let base = ["trial","2024-02","31","120"]
        try due(base+["open"])
        try due(base+["delay","2024-03-01"])
        try due(["other","2024-08","31","50","open"])
        try due(["outside","2024-09","1","70","open"])
        let frozen = try state().month("2024-02")
        let accounts = "bank=700000,cash=300000"
        XCTAssertEqual(try frozen.trial(accounts,income:"0",expense:"0",paid:"0").balances.last,1000000)
        XCTAssertEqual(try frozen.trial(accounts,income:"0",expense:"0",paid:"0",includeDue:true).balances.last,999830)
        try due(base+["skip"])
        XCTAssertEqual(try state().month("2024-02").trial(accounts,income:"0",expense:"0",paid:"0",includeDue:true).balances.first,1000000)
        XCTAssertEqual(try frozen.trial(accounts,income:"0",expense:"0",paid:"0",includeDue:true).balances.first,999880)
        for text in ["bank=700001","bank=700000,bank=700000","salary=-1000000"] {
            XCTAssertThrowsError(try report.trial(text,income:"0",expense:"0",paid:"0"))
        }
    }

    func testSharedProof() throws {
        let env=ProcessInfo.processInfo.environment
        guard let folder=env["CONNOR_PROOF_PATH"] else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ name:String) throws -> [Data] {
            let path=name=="base" ? try XCTUnwrap(env["CONNOR_CLAIM_PATH"]) : folder
            let file=URL(fileURLWithPath:path).appendingPathComponent(name+".json")
            let records=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
            return try records.map { try $0.open(owner:"42",epoch:"1",key:key) }
        }
        var rows=try load("base")
        func view() throws -> EntityStream { try EntityStream.replay(rows,book:seed.bookID) }
        let before=try EntityLedger(view()).totals.balances
        let tx=try EntityStream.parse(rows[1],book:seed.bookID).affected_ids[0]
        let bytes=try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent("receipt.txt"))
        let edit=try EntityProof.change(view(),tx,bytes:bytes)
        let id=edit.affected_ids[0]
        let own=try JSONEncoder().encode(edit)
        if env["CONNOR_PROOF_EXPORT"] != nil { rows.append(own) }
        else {
            for name in ["windows","android","linux","harmony","mac","ios"] { rows += try load(name) }
            let mixed=try view()
            let chosen=try EntityStream.parse(rows[7],book:seed.bookID)
            XCTAssertEqual(mixed.heads[id]?.count,6)
            rows.append(try JSONEncoder().encode(mixed.combine([id:chosen.op_id],book:seed.bookID)))
            XCTAssertEqual(rows.count,14)
        }
        let proof=try XCTUnwrap(EntityLedger(view()).proofs[id])
        XCTAssertTrue(proof.matches(bytes))
        var bad=bytes
        bad[0] ^= 1
        XCTAssertFalse(proof.matches(bad))
        XCTAssertFalse(proof.matches(bytes.dropLast()))
        rows.append(try JSONEncoder().encode(EntityProof.change(view(),id,bytes:nil)))
        XCTAssertNil(try EntityLedger(view()).proofs[id]?.version)
        XCTAssertEqual(try EntityLedger(view()).totals.balances,before)
        if let output=env["CONNOR_PROOF_EXPORT"] {
            let record=try FinanceRecord.seal(own,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        }
        print("Accepted shared proof")
    }

    func testSharedRepayment() throws {
        let env=ProcessInfo.processInfo.environment
        guard let folder=env["CONNOR_REPAYMENT_PATH"] else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ name:String) throws -> [Data] {
            let file=URL(fileURLWithPath:folder).appendingPathComponent(name+".json")
            let records=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
            return try records.map { try $0.open(owner:"42",epoch:"1",key:key) }
        }
        var rows=try load("base")
        func view() throws -> EntityStream { try EntityStream.replay(rows,book:seed.bookID) }
        let initial=try view()
        let n=env["CONNOR_REPAYMENT_WRITER"]=="ios" ? 250 : 240
        let fields=["2024-02","2024-02-29","bank","loan",String(n),"interest","30","fees","5"]
        let edit=try EntityEntry.repayment(initial,fields)
        let id=edit.affected_ids[0]
        for (i,v) in [(4,"1001"),(4,"0"),(7,"interest"),(6,"-1")] {
            var bad=fields
            bad[i]=v
            XCTAssertThrowsError(try EntityEntry.repayment(initial,bad))
        }
        let own=try JSONEncoder().encode(edit)
        if env["CONNOR_REPAYMENT_EXPORT"] != nil {
            rows.append(own)
        } else {
            for name in ["windows","android","linux","harmony","mac","ios"] { rows += try load(name) }
            let mixed=try view()
            let chosen=try EntityStream.parse(rows[11],book:seed.bookID)
            XCTAssertEqual(mixed.heads[id]?.count,6)
            rows.append(try JSONEncoder().encode(mixed.combine([id:chosen.op_id],book:seed.bookID)))
            XCTAssertEqual(rows.count,18)
            XCTAssertEqual(try EntityLedger(view()).totals.balances["loan"],-800)
        }
        let totals=try EntityLedger(view()).totals
        XCTAssertEqual(totals.expense,155)
        XCTAssertEqual(totals.knownAssets,345)
        XCTAssertThrowsError(try EntityEntry.repayment(view(),fields))
        var revised=fields
        revised[4]="1000"
        revised[6]="20"
        for (i,v) in [(4,"1001"),(2,"cash"),(0,"2024-03")] {
            var bad=revised
            bad[i]=v
            XCTAssertThrowsError(try EntityEntry.repayment(view(),bad,correcting:true))
        }
        let change=try EntityEntry.repayment(view(),revised,correcting:true)
        XCTAssertTrue(change.dependencies.isEmpty)
        rows.append(try JSONEncoder().encode(change))
        XCTAssertEqual(try EntityLedger(view()).totals.balances["loan"],0)
        XCTAssertEqual(try EntityLedger(view()).totals.knownAssets,355)
        let month=try view().month("2024-02")
        XCTAssertEqual(month.amount(.debt),0)
        let payment=EntityEntry(kind:.transfer,date:"2024-03-01",funding:"bank",other:"loan",minor:"10")
        rows.append(try JSONEncoder().encode(payment.edit(view(),journal:seed)))
        let nextMonth=try view().month("2024-03")
        XCTAssertEqual(nextMonth.amount(.debt),-10)
        XCTAssertEqual(nextMonth.contributions[.debt]?.map(\.amount).sorted(),[-1000,-10,1000])
        XCTAssertEqual(try view().month("2024-02").amount(.debt),0)
        rows.removeLast()
        XCTAssertThrowsError(try EntityEntry.repayment(view(),revised,correcting:true))
        let cancel=try EntityEntry(kind:.void,original:id).edit(view(),journal:seed)
        rows.append(try JSONEncoder().encode(cancel))
        XCTAssertThrowsError(try EntityEntry.repayment(view(),revised,correcting:true))
        XCTAssertThrowsError(try EntityEntry.repayment(view(),fields))
        XCTAssertEqual(try EntityLedger(view()).totals.knownAssets,380)
        if let output=env["CONNOR_REPAYMENT_EXPORT"] {
            let record=try FinanceRecord.seal(own,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        }
        print("Accepted shared repayment")
    }

    func testSharedSavings() throws {
        let env=ProcessInfo.processInfo.environment
        guard let folder=env["CONNOR_SAVING_PATH"],let month=env["CONNOR_MONTH_INTEROP"] else { return }
        let key=SymmetricKey(data:Data(repeating:10,count:32))
        func load(_ root:String,_ name:String) throws -> [Data] {
            let file=URL(fileURLWithPath:root).appendingPathComponent(name+".json")
            let records=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
            return try records.map { try $0.open(owner:"42",epoch:"1",key:key) }
        }
        var rows=try load(month,"windows")+load(month,"android")
        func view() throws -> EntityStream { try EntityStream.replay(rows,book:seed.bookID) }
        let origin=try view()
        XCTAssertThrowsError(try EntitySaving.revise(origin,"bank","329",["reserve","100"]))
        XCTAssertThrowsError(try EntitySaving.revise(origin,"bank","330",["reserve","331"]))
        XCTAssertThrowsError(try EntitySaving.revise(origin,"bank","0",[]))
        let amount=env["CONNOR_SAVING_WRITER"]=="ios" ? "150" : "140"
        let edit=try EntitySaving.revise(origin,"bank","330",["reserve",amount])
        let own=try JSONEncoder().encode(edit)
        if let output=env["CONNOR_SAVING_EXPORT"] {
            rows.append(own)
            let updated=try EntityLedger(view())
            XCTAssertEqual(updated.savings["bank"]?.reserved,Int64(amount))
            XCTAssertEqual(updated.totals.knownAssets,380)
            let record=try FinanceRecord.seal(own,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        } else {
            for name in ["windows","android","linux","harmony","mac","ios"] { rows += try load(folder,name) }
            let mixed=try view()
            let winner=try EntityStream.parse(rows[7],book:seed.bookID)
            let id=winner.affected_ids[0]
            XCTAssertEqual(mixed.heads[id]?.count,6)
            rows.append(try JSONEncoder().encode(mixed.combine([id:winner.op_id],book:seed.bookID)))
            XCTAssertTrue(try EntityLedger(view()).savingSummary.contains("可分配 230"))
            let cut=try view().month("2024-02")
            XCTAssertEqual(try cut.trial("bank=330,cash=50",income:"0",expense:"0",paid:"0").balances.last,380)
            XCTAssertEqual(try cut.trial("bank=330,cash=50",income:"0",expense:"0",paid:"0",includeSaving:true).balances.last,280)
            XCTAssertEqual(try cut.trial("cash=50",income:"0",expense:"0",paid:"0",includeSaving:true).balances.last,50)
            let pay=EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"8")
            rows.append(try JSONEncoder().encode(pay.edit(view(),journal:seed)))
            XCTAssertEqual(try EntityLedger(view()).savings["bank"]?.suspended,true)
            let changed=try view().month("2024-02")
            XCTAssertThrowsError(try changed.trial("bank=322",income:"0",expense:"0",paid:"0",includeSaving:true))
        }
        rows.append(try JSONEncoder().encode(EntitySaving.revise(view(),"bank","0",[])))
        XCTAssertEqual(try EntityLedger(view()).savings["bank"]?.reserved,0)
        let released=try view().month("2024-02")
        XCTAssertThrowsError(try ProtectedMonthQuestion.savingAmount(origin.month("2024-02"),page:0))
        XCTAssertTrue(try ProtectedMonthQuestion.savingAmount(released,page:0).contains("期末预留 0"))
        XCTAssertTrue(try ProtectedMonthQuestion.savingAmount(released,page:1).contains("bank · 已释放"))
        XCTAssertThrowsError(try ProtectedMonthQuestion.savingAmount(released,page:2))
        print("Accepted shared saving")
    }

    func testHistoricalDeliveryArchive() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let folder=env["CONNOR_FROZEN_PATH"],let cuts=env["CONNOR_CUTS_PATH"],let monthly=env["CONNOR_MONTH_INTEROP"] else { return }
        func load(_ path:String,_ name:String) throws -> Data {
            try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent(name))
        }
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let material=Data(repeating:26,count:32).base64EncodedString()
        let graph=try codec.read(load(cuts,"base.bin"),material:Data(repeating:24,count:32).base64EncodedString())
        let packets=Array(try JSONDecoder().decode([FinanceRecord].self,from:load(monthly,"windows.json")).prefix(3))
        let device="00000000-0000-4000-8000-000000000099"
        let marks=[FrozenEntityEvidence.Receipt(device:device,record:packets[1].recordId,cursor:31,verified:false),
                   FrozenEntityEvidence.Receipt(device:device,record:packets[2].recordId,cursor:32,verified:true)]
        let bytes=try codec.sealFrozen(.init(history:graph,packets:packets,receipts:marks),material:material)
        func verify(_ data:Data) throws {
            let frozen=try codec.readFrozen(data,material:material)
            XCTAssertEqual(packets.sorted { $0.recordId<$1.recordId },frozen.packets)
            XCTAssertEqual(marks,frozen.receipts?.sorted { $0.cursor<$1.cursor })
            XCTAssertEqual(Set(graph.rows),Set(frozen.history.rows))
            XCTAssertEqual(graph.cuts,frozen.history.cuts)
            XCTAssertThrowsError(try codec.read(data,material:material))
        }
        try verify(bytes)
        let text=String(decoding:try BackupContainer.open(bytes,material:material),as:UTF8.self)
        for (from,to) in [("|31|","|32|"),("|verified","|unknown"),("|31|","|031|"),("||pending","|1|pending"),
                          (packets[0].envelope.nonce,packets[1].envelope.nonce)] {
            let bad=try BackupContainer.seal(Data(text.replacingOccurrences(of:from,with:to).utf8),material:material)
            XCTAssertThrowsError(try codec.readFrozen(bad,material:material))
        }
        if let output=env["CONNOR_FROZEN_EXPORT"] {
            try bytes.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        } else {
            for name in ["windows","mac","ios","android","linux","harmony"] { try verify(load(folder,name+".bin")) }
        }
        let host=try service()
        let lab=try WritableBranches(session:host.session,root:root.appendingPathComponent("frozen"),master:master,book:seed.bookID)
        let preview=try await lab.prepareGraphs([bytes],material:material,template:seed,includeFrozen:true)
        XCTAssertEqual(preview.summary.frozenCount,3)
        XCTAssertEqual(preview.summary.frozenVerified,1)
        XCTAssertEqual(preview.summary.frozenAwaiting,1)
        try await lab.confirm(preview.token)
        let ask=ProtectedMonthQuestion()
        let original=try await lab.localMonths("2024-02")
        let ticket=try await ask.prepare(.branch(lab),report:original[0],version:1,metric:.expense,page:0)
        let amount=try await ask.answer(ticket)
        XCTAssertTrue(amount.hasSuffix("\n60"))
        XCTAssertFalse(amount.contains("流水"))
        do { _=try await ask.answer(ticket);XCTFail() } catch FinanceError.denied {}
        do {
            _=try await ask.prepare(.branch(lab),report:original[1],version:1,metric:.expense,page:0)
            XCTFail("wrong report version")
        } catch FinanceError.stale {}
        let detail=try await ask.prepare(.branch(lab),report:original[1],version:2,metric:.expense,page:1)
        let lines=try await ask.answer(detail)
        XCTAssertTrue(lines.contains("120"))
        XCTAssertTrue(lines.contains("操作"))
        let canceled=try await ask.prepare(.branch(lab),report:original[0],version:1,metric:.income,page:0)
        await ask.cancel()
        do { _=try await ask.answer(canceled);XCTFail() } catch FinanceError.denied {}
        let saving=try await lab.prepareLocalSaving(["bank","330","reserve","100"])
        XCTAssertTrue(saving.detail.contains("可分配 230"))
        let staleQuestion=try await ask.prepare(.branch(lab),report:original[0],version:1,metric:.income,page:0)
        try await lab.confirmLocal(saving.token)
        do { _=try await ask.answer(staleQuestion); XCTFail() } catch FinanceError.stale {}
        let cut=try await lab.prepareLocalMonth("2024-02")
        try await lab.confirmLocal(cut.token)
        let reports=try await lab.localMonths("2024-02")
        let saved=try XCTUnwrap(reports.last)
        let totalTicket=try await ask.prepare(.branch(lab),report:saved,version:reports.count,metric:.saving,page:0)
        let summary=try await ask.answer(totalTicket)
        XCTAssertTrue(summary.contains("可分配 230"))
        XCTAssertFalse(summary.contains("reserve"))
        let detailTicket=try await ask.prepare(.branch(lab),report:saved,version:reports.count,metric:.saving,page:1)
        let breakdown=try await ask.answer(detailTicket)
        XCTAssertTrue(breakdown.contains("reserve · 100"))
        XCTAssertTrue(breakdown.contains("依据操作"))
        let edit=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"8"))
        XCTAssertTrue(edit.detail.contains("分配暂停"))
        try await lab.confirmLocal(edit.token)
        let fresh=BackupContainer.newRecoveryMaterial()
        do {
            _=try await lab.exportGraphs(material:fresh)
            XCTFail("frozen records omitted")
        } catch FinanceError.denied {}
        let updated=try await lab.exportGraphs(material:fresh,includeFrozen:true)
        let restored=try codec.readFrozen(updated,material:fresh)
        XCTAssertEqual(restored.packets,packets.sorted { $0.recordId<$1.recordId })
        XCTAssertEqual(restored.receipts?.sorted { $0.cursor<$1.cursor },marks)
        XCTAssertEqual(try EntityStream.replay(restored.history.rows,book:seed.bookID).month("2024-02").totals.expense,128)
        try await lab.close()
        print("Accepted frozen delivery history")
    }

    func testPortableImportCandidates() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_EVIDENCE_PATH"] else { return }
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let material=Data(repeating:25,count:32).base64EncodedString()
        func load(_ name:String) throws -> Data {
            try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent(name+".bin"))
        }
        let base=try load("base")
        let original=try codec.read(base,material:material)
        let review=try original.audit(seed)
        XCTAssertEqual(review.reviewed,101)
        let first=try XCTUnwrap(review.projection(seed).verifiedImports?.groups.first)
        let id=try SourceRevision.entity(first.source)
        let choice=try XCTUnwrap(first.disputed.first(where:{ $0.amount==100 }))
        let host=try service()
        let lab=try WritableBranches(session:host.session,root:root.appendingPathComponent("source-evidence"),master:master,book:seed.bookID)
        let preview=try await lab.prepareGraphs([base],material:material,template:seed)
        try await lab.confirm(preview.token)
        let undo=try await lab.prepareLocalSource(id,selected:"")
        XCTAssertTrue(undo.detail.contains("101 → 0"))
        try await lab.confirmLocal(undo.token)
        let change=try await lab.prepareLocalSource(id,selected:choice.operation)
        XCTAssertTrue(change.detail.contains("0 → 100"))
        try await lab.confirmLocal(change.token)
        let revised=try await lab.exportGraphs(material:material)
        try await lab.close()
        func verify(_ bytes:Data) throws {
            let history=try codec.reconcileHistory([base,bytes,base],material:material)
            XCTAssertEqual(history.imports,original.imports)
            XCTAssertEqual(history.rows.count,3)
            XCTAssertEqual(try history.audit(seed).reviewed,100)
        }
        try verify(revised)
        var missing=original
        missing.imports.removeValue(forKey:try XCTUnwrap(missing.imports.keys.first))
        XCTAssertThrowsError(try codec.seal(missing,material:material))
        if let output=env["CONNOR_EVIDENCE_EXPORT"] {
            try revised.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        } else {
            let files = try ["windows","mac","ios","linux","android","harmony"].map(load)
            for bytes in files { try verify(bytes) }
            let union = try codec.reconcileHistory(files,material:material)
            XCTAssertEqual(union.rows.count,13)
            let pending = try union.audit(seed)
            XCTAssertEqual(pending.reviewed,0)
            let heads = try XCTUnwrap(pending.projection(seed).heads[id])
            XCTAssertEqual(heads.count,6)
            let copy = try WritableBranches(session:host.session,root:root.appendingPathComponent("six-evidence"),master:master,book:seed.bookID)
            let draft = try await copy.prepareGraphs(files + Array(files.reversed()),material:material,template:seed)
            try await copy.confirm(draft.token)
            let list = try await copy.localSummary()
            for op in heads { XCTAssertTrue(list.contains(id+"="+op)) }
            let amount = env["CONNOR_SOURCEVOTE_WRITER"] == "ios" ? 101 : 100
            let resolve: WritableBranches.LocalPreview
            if amount == 101 {
                let selected = try XCTUnwrap(first.disputed.first(where:{ $0.amount==101 }))
                resolve = try await copy.prepareLocalSource(id,selected:selected.operation)
            } else {
                resolve = try await copy.prepareLocalDecision([id:heads[0]])
            }
            XCTAssertTrue(resolve.detail.contains("\(amount) 分"))
            try await copy.confirmLocal(resolve.token)
            let saved = try await copy.exportGraphs(material:material)
            let final = try codec.reconcileHistory(files+[saved],material:material)
            XCTAssertEqual(final.rows.count,14)
            XCTAssertEqual(try final.audit(seed).reviewed,Int64(amount))
            let decisions = try final.rows.map { try EntityStream.parse($0,book:seed.bookID) }.filter { $0.kind == "entity.resolve" }
            XCTAssertEqual(decisions.map(\.parents),[heads])
            try await copy.close()
            if let output = env["CONNOR_SOURCEVOTE_EXPORT"] {
                try saved.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
            } else if let folder=env["CONNOR_SOURCEVOTE_PATH"] {
                let votes = try ["windows","android","linux","harmony","mac","ios"].map {
                    try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent($0+".bin"))
                }
                let shared = try codec.reconcileHistory(votes+files,material:material)
                XCTAssertEqual(shared.rows.count,19)
                let split = try shared.audit(seed)
                XCTAssertEqual(split.reviewed,0)
                let candidates = try XCTUnwrap(split.projection(seed).heads[id])
                XCTAssertEqual(candidates.count,6)
                let desk = try WritableBranches(session:host.session,root:root.appendingPathComponent("second-vote"),master:master,book:seed.bookID)
                let received = try await desk.prepareGraphs(votes,material:material,template:seed)
                try await desk.confirm(received.token)
                let choose = try await desk.prepareLocalSource(id,selected:choice.operation)
                try await desk.confirmLocal(choose.token)
                let result = try await desk.exportGraphs(material:material)
                let checked = try codec.reconcileHistory(votes+[result],material:material)
                XCTAssertEqual(checked.rows.count,20)
                XCTAssertEqual(try checked.audit(seed).reviewed,100)
                let edits = try checked.rows.map { try EntityStream.parse($0,book:seed.bookID) }
                XCTAssertEqual(edits.filter { $0.parents==candidates }.count,1)
                try await desk.close()
            }
        }
        print("Accepted source evidence")
    }

    func testCrossDeviceFrozenMonths() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_CUTS_PATH"],let writer=env["CONNOR_CUTS_WRITER"] else { return }
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let material=Data(repeating:24,count:32).base64EncodedString()
        func load(_ name:String) throws -> Data {
            try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent(name+".bin"))
        }
        let base=try load("base")
        let host=try service()
        let lab=try WritableBranches(session:host.session,root:root.appendingPathComponent("cuts"),master:master,book:seed.bookID)
        let preview=try await lab.prepareGraphs([base],material:material,template:seed)
        try await lab.confirm(preview.token)
        let period="2024-02"
        let before=try await lab.localMonths(period)
        XCTAssertEqual(before.map { $0.totals.expense },[60,120])
        let n:Int64=writer=="mac" ? 14 : 15
        let edit=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:String(n)))
        try await lab.confirmLocal(edit.token)
        let next=try await lab.prepareLocalMonth(period)
        try await lab.confirmLocal(next.token)
        let after=try await lab.localMonths(period)
        XCTAssertEqual(after.map { $0.totals.netAssets },[440,380,380-n])
        let result=try await lab.exportGraphs(material:material)
        try await lab.close()
        func verify(_ bytes:Data,_ value:Int64) throws {
            let history=try codec.reconcileHistory([base,bytes,base],material:material)
            let view=try EntityStream.replay(history.rows,book:seed.bookID)
            let cuts=try view.months(period,cuts:history.cuts[period] ?? [],book:seed.bookID)
            XCTAssertEqual(cuts.map { $0.totals.expense },[60,120,120+value])
            XCTAssertEqual(cuts.map { $0.totals.netAssets },[440,380,380-value])
        }
        try verify(result,n)
        XCTAssertThrowsError(try codec.reconcileHistory([result,load("windows")],material:material))
        if let output=env["CONNOR_CUTS_EXPORT"] {
            try result.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        } else {
            for (index,name) in ["windows","android","linux","harmony","mac","ios"].enumerated() {
                try verify(load(name),Int64(10+index))
            }
        }
        print("Accepted portable monthly versions")
    }

    func testDefaultDiagnosticsNeverIncludePrivateFinanceFields() throws {
        let marker="SYNTHETIC_LEDGER_6d74"
        let row=EntityStream.Cell(kind:"posting",value:marker,operation:marker)
        let record=FinanceRecord(recordId:marker,envelope:.init(alg:"A256GCM",keyVersion:"1",nonce:marker,ciphertext:marker))
        let posting=Posting(id:marker,business_date:"2024-02-29",entries:[],note:marker)
        for value:Any in [row as Any,record,record.envelope,posting,EntityStream.Edit.Body(changes:[[marker]])] {
            var detail=""
            dump(value,to:&detail)
            for text in [String(describing:value),String(reflecting:value),detail] {
                XCTAssertFalse(text.contains(marker))
            }
        }
        XCTAssertEqual(try JSONDecoder().decode(FinanceRecord.self,from:JSONEncoder().encode(record)),record)
        XCTAssertEqual(try JSONDecoder().decode(Posting.self,from:JSONEncoder().encode(posting)),posting)
    }

    func testProofNeedsLocalOriginalOnWritableSwitch() async throws {
        let host=try service(),access=grant(host)
        let setup=try await host.prepareSharedEntry(.init(kind:.setup),access:access)
        _=try await host.confirmEntity(setup.ticket,access:access)
        let payment=try await host.prepareSharedEntry(.init(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"100"),access:access)
        let tx=try XCTUnwrap(payment.after.values.keys.first { payment.before.values[$0]==nil })
        _=try await host.confirmEntity(payment.ticket,access:access)
        let data=Data("synthetic receipt".utf8)
        let doc=try await host.prepareOriginal(data)
        try await host.confirmOriginal(doc.id)
        let raw=try EntityProof.change(payment.after,tx,bytes:data)
        do {
            _=try await host.prepareEntity(JSONEncoder().encode(raw),access:access)
            XCTFail("unverified direct digest")
        } catch FinanceError.denied {}
        let link=try await host.prepareSharedProof(tx,document:doc.id,access:access,displayed:payment.after)
        let id=raw.affected_ids[0]
        _=try await host.confirmEntity(link.ticket,access:access)
        try await host.verifySharedProof(id,document:doc.id,access:access,displayed:link.after)
        let dir=root.appendingPathComponent("proof-lab")
        let lab=try WritableBranches(session:host.session,root:dir,master:master,book:seed.bookID)
        var first=""
        for originals in [false,true] {
            let draft=try await host.beginReviewedBackup(includingOriginals:originals,access:access)
            let file=try await host.confirmLocalBackup(id:draft.id,reentered:draft.material)
            let open=try await lab.prepare(file,material:draft.material)
            try await lab.confirm(open.token)
            if originals {
                try await lab.verifyLocalProof(id,document:doc.id)
                let remove=try await lab.prepareLocalProof(id,document:nil)
                try await lab.confirmLocal(remove.token)
                do { try await lab.verifyLocalProof(id,document:doc.id); XCTFail() } catch {}
                let renew=try await lab.prepareLocalProof(tx,document:doc.id)
                try await lab.confirmLocal(renew.token)
                try await lab.verifyLocalProof(id,document:doc.id)
            } else {
                first=draft.material
                do { try await lab.verifyLocalProof(id,document:doc.id); XCTFail() } catch {}
            }
        }
        let back=try await lab.prepareRollback(material:first)
        try await lab.confirm(back.token)
        do { try await lab.verifyLocalProof(id,document:doc.id); XCTFail() } catch {}
        try await lab.close()
    }

    func testSevenGroupsReopenRollback() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_GRAPH_PATH"],env["CONNOR_PROOF_PATH"] != nil,
              env["CONNOR_REPAYMENT_PATH"] != nil,env["CONNOR_POSITION_PATH"] != nil,
              env["CONNOR_SAVING_PATH"] != nil,env["CONNOR_DUE_PATH"] != nil,
              env["CONNOR_PROOF_EXPORT"]==nil else { return }
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let key=Data(repeating:23,count:32).base64EncodedString()
        let base=try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent("base.bin"))
        var rows=try codec.open(base,material:key)
        func read(_ family:String,_ writer:String) throws -> [Data] {
            let dir=try XCTUnwrap(env[family=="BUDGET" ? "CONNOR_BUDGET_VOTES":"CONNOR_"+family+"_PATH"])
            let raw=try Data(contentsOf:URL(fileURLWithPath:dir).appendingPathComponent(writer+".json"))
            return try JSONDecoder().decode([FinanceRecord].self,from:raw).map {
                try $0.open(owner:"42",epoch:"1",key:SymmetricKey(data:Data(repeating:10,count:32)))
            }
        }
        let families=["POSITION","DUE","SAVING","PROOF","REPAYMENT"]
        for (family,start) in [("POSITION",1),("DUE",7),("REPAYMENT",7)] {
            rows+=try read(family,"base").dropFirst(start)
        }
        for family in families {
            for name in ["windows","android","harmony","linux","ios","mac"] { rows+=try read(family,name) }
        }
        rows.reverse()
        XCTAssertEqual(rows.count,69)
        let mixed=try EntityStream.replay(rows,book:seed.bookID)
        XCTAssertEqual(mixed.conflicts.count,7)
        for id in mixed.conflicts { XCTAssertEqual(mixed.heads[id]?.count,6) }
        XCTAssertThrowsError(try mixed.month("2024-02"))
        let material=Data(repeating:26,count:32).base64EncodedString()
        if let output=env["CONNOR_COMBINED_EXPORT"] {
            let writer=try XCTUnwrap(env["CONNOR_PROOF_WRITER"])
            var picked=rows
            for family in families+["CLAIM","BUDGET"] {
                let chosen=try EntityStream.parse(read(family,writer)[0],book:seed.bookID)
                let state=try EntityStream.replay(picked,book:seed.bookID)
                let edit=try state.combine([chosen.affected_ids[0]:chosen.op_id],book:seed.bookID)
                picked.append(try JSONEncoder().encode(edit))
            }
            let packet=try codec.seal(picked,material:material)
            XCTAssertEqual(try codec.open(packet,material:material).count,76)
            try packet.write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
        }
        if let dir=env["CONNOR_COMBINED_PATH"] {
            let copies=try ["windows","android","harmony","linux","mac","ios"].map {
                try Data(contentsOf:URL(fileURLWithPath:dir).appendingPathComponent($0+".bin"))
            }
            let original=Set(rows)
            let decisions=try codec.open(copies[0],material:material).filter { !original.contains($0) }
            XCTAssertEqual(decisions.count,7)
            let authors=["windows","android","harmony","linux","mac","ios"]
            let recordKey=SymmetricKey(data:Data(repeating:10,count:32))
            func edits(_ index:Int) throws -> [Data] {
                let added=try codec.open(copies[index],material:material).filter { !original.contains($0) }
                return try added.sorted {
                    try EntityStream.parse($0,book:seed.bookID).affected_ids[0] < EntityStream.parse($1,book:seed.bookID).affected_ids[0]
                }
            }
            if let output=env["CONNOR_OPS_OUTPUT"] {
                let index=try XCTUnwrap(authors.firstIndex(of:env["CONNOR_PROOF_WRITER"] ?? ""))
                let own=try edits(index)
                XCTAssertEqual(own.count,7)
                let batch=try own.map { try FinanceRecord.seal($0,owner:"42",epoch:"1",version:"1",key:recordKey) }
                XCTAssertEqual(try batch.map { try $0.open(owner:"42",epoch:"1",key:recordKey) },own)
                try JSONEncoder().encode(batch).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
            }
            if let path=env["CONNOR_COMBINED_OPS"] {
                let client=try service(at:root.appendingPathComponent(financeID()))
                let access=ImportSendAccess(session:client.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                                            enabled:true,version:1,keys:["1":recordKey])
                var cursor=0
                func deliver(_ records:[FinanceRecord]) async throws {
                    let start=cursor
                    let peer=financeID()
                    var delivered=[FinanceInbox.Delivery]()
                    for record in records {
                        cursor+=1
                        delivered.append(.init(cursor:String(cursor),deviceId:peer,recordId:record.recordId,envelope:record.envelope))
                    }
                    let page=FinanceInbox.Page(records:delivered,nextCursor:String(cursor),highWater:String(cursor),hasMore:false)
                    try await client.receivePage(scope:client.session.scope,after:String(start),data:JSONEncoder().encode(page))
                }
                var incoming=[Data]()
                for (index,name) in authors.enumerated() {
                    let file=URL(fileURLWithPath:path).appendingPathComponent(name+".json")
                    let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                    let opened=try batch.map { try $0.open(owner:"42",epoch:"1",key:recordKey) }
                    XCTAssertEqual(opened,try edits(index))
                    incoming+=opened
                    try await deliver(Array(batch.reversed()))
                }
                XCTAssertEqual(try EntityStream.replay(incoming,book:seed.bookID).waiting.count,42)
                try await deliver(rows.map { try FinanceRecord.seal($0,owner:"42",epoch:"1",version:"1",key:recordKey) })
                XCTAssertEqual(try EntityStream.replay(incoming+rows+incoming,book:seed.bookID).conflicts.count,7)
                for raw in decisions {
                    let chosen=try EntityStream.parse(raw,book:seed.bookID)
                    let before=try await client.inspectEntities(access)
                    let pick=try await client.prepareCombined([chosen.affected_ids[0]:chosen.op_id],displayed:before,access:access)
                    _=try await client.confirmEntity(pick.ticket,access:access)
                }
                let result=try await client.inspectEntities(access)
                XCTAssertEqual(try EntityLedger(result).totals.knownAssets,345)
                print("Accepted seven groups from 42 incremental deliveries")
            }
            var unified=try codec.reconcileHistory(copies+[copies[0]],material:material).rows
            XCTAssertEqual(unified.count,111)
            for raw in decisions {
                let choice=try EntityStream.parse(raw,book:seed.bookID)
                let state=try EntityStream.replay(unified,book:seed.bookID)
                let edit=try state.combine([choice.affected_ids[0]:choice.op_id],book:seed.bookID)
                XCTAssertEqual(edit.parents.count,6)
                unified.append(try JSONEncoder().encode(edit))
            }
            XCTAssertEqual(unified.count,118)
            XCTAssertEqual(try EntityLedger(EntityStream.replay(unified,book:seed.bookID)).totals.knownAssets,345)
        }
        let host=try service()
        let directory=root.appendingPathComponent("combined")
        let lab=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        let archive=try codec.seal(rows,material:key)
        for _ in 0..<2 {
            let first=try await lab.prepareGraphs([archive],material:key,template:seed)
            try await lab.confirm(first.token)
        }
        for family in families+["CLAIM","BUDGET"] {
            let chosen=try EntityStream.parse(read(family,"windows")[0],book:seed.bookID)
            let choice=try await lab.prepareLocalDecision([chosen.affected_ids[0]:chosen.op_id])
            try await lab.confirmLocal(choice.token)
        }
        let updated=try await lab.exportGraphs(material:key)
        let revised=try codec.open(updated,material:key)
        XCTAssertEqual(revised.count,76)
        let ledger=try EntityLedger(EntityStream.replay(revised,book:seed.bookID))
        XCTAssertEqual(ledger.totals.knownAssets,345)
        let statement=try EntityStream.replay(revised,book:seed.bookID).month("2024-02")
        XCTAssertEqual(statement.amount(.debt),800)
        XCTAssertEqual(statement.contributions[.debt]?.map(\.amount).sorted(),[-200,1000])
        XCTAssertEqual(ledger.totals.expense,155)
        XCTAssertEqual(ledger.savings["bank"]?.suspended,true)
        XCTAssertEqual(ledger.proofs.values.first?.stale,false)
        let write=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"20"))
        try await lab.confirmLocal(write.token)
        try await lab.close()
        let again=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        let value=try await again.localSummary()
        XCTAssertTrue(value.contains("隔离费用 175"))
        let back=try await again.prepareRollback(material:key)
        try await again.confirm(back.token)
        let disputed=try await again.localSummary()
        XCTAssertTrue(disputed.contains("原始争议"))
        let forward=try await again.prepareRollback(material:key)
        try await again.confirm(forward.token)
        let restored=try await again.localSummary()
        XCTAssertEqual(value,restored)
        try await again.close()
        print("Accepted seven simultaneous conflicts")
    }

    func testPortableGraphActivationAndRollback() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["CONNOR_GRAPH_PATH"],env["CONNOR_GRAPH_EXPORT"]==nil else { return }
        func load(_ name:String) throws -> Data {
            try Data(contentsOf:URL(fileURLWithPath:path).appendingPathComponent(name+".bin"))
        }
        let host=try service()
        let directory=root.appendingPathComponent("graph")
        let key=Data(repeating:23,count:32).base64EncodedString()
        let lab=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        let copies=try ["windows","android","linux","harmony","mac","ios"].map(load)
        let combined=try await lab.prepareGraphs(copies,material:key,template:seed)
        XCTAssertEqual(combined.summary.frozenInputCount,43)
        try await lab.confirm(combined.token)
        let next=try await lab.prepareGraphs([load("linux")],material:key,template:seed)
        XCTAssertEqual(next.summary.frozenInputCount,33)
        XCTAssertEqual(next.summary.operationCount,0)
        try await lab.confirm(next.token)
        let write=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-02-29",funding:"bank",other:"food",minor:"20"))
        try await lab.confirmLocal(write.token)
        try await lab.close()
        let again=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        let value=try await again.localSummary()
        XCTAssertTrue(value.contains("隔离费用 140"))
        let back=try await again.prepareRollback(material:key)
        try await again.confirm(back.token)
        let disputed=try await again.localSummary()
        XCTAssertTrue(disputed.contains("原始争议"))
        let forward=try await again.prepareRollback(material:key)
        try await again.confirm(forward.token)
        let restored=try await again.localSummary()
        XCTAssertEqual(value,restored)
        try await again.close()
    }

    func testSharedClaimExchange() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["CONNOR_CLAIM_PATH"] else { return }
        let key = SymmetricKey(data:Data(repeating:10,count:32))
        func read(_ name:String) throws -> [Data] {
            let file = URL(fileURLWithPath:dir).appendingPathComponent(name+".json")
            return try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file)).map {
                try $0.open(owner:"42",epoch:"1",key:key)
            }
        }
        let frames = try read("base")
        let id = try EntityStream.parse(frames[1],book:seed.bookID).affected_ids[0]
        for (n,balance) in [(3,80000),(5,30000),(7,0)] {
            let view = try EntityStream.replay(Array(frames.prefix(n).reversed()),book:seed.bookID)
            let ledger = try EntityLedger(view)
            XCTAssertEqual(ledger.claims[id]?.outstanding,Int64(balance))
            XCTAssertTrue(try view.month("2024-02").claimSummary.contains("待收 \(balance)"))
            XCTAssertTrue(try view.month("2024-01").claimSummary.isEmpty)
            let report = try view.month("2024-02")
            XCTAssertFalse(report.eligible.contains("cash"))
            XCTAssertTrue(report.allocations.contains(where:{ $0.contains(id) }))
            XCTAssertEqual(ledger.totals.expense,0)
        }
        let state = try EntityStream.replay(frames,book:seed.bookID)
        if let file = env["CONNOR_CLAIM_EXPORT"] {
            let edit = try EntityLedger.link(state,advance:id,repayments:env["CONNOR_CLAIM_WRITER"] == "mac" ? nil : [])
            let raw = try JSONEncoder().encode(edit)
            _ = try EntityStream.replay(frames+[raw],book:seed.bookID)
            let packet = try FinanceRecord.seal(raw,owner:"42",epoch:"1",version:"1",key:key)
            try JSONEncoder().encode([packet]).write(to:URL(fileURLWithPath:file),options:.withoutOverwriting)
        } else {
            let peer = try ["windows","android","mac","ios","harmony","linux"].flatMap(read)
            let mixed = try EntityStream.replay(peer+frames,book:seed.bookID)
            let first = try EntityStream.parse(peer[0],book:seed.bookID)
            XCTAssertEqual(mixed.conflicts.count,1)
            let pick = try mixed.combine([first.affected_ids[0]:first.op_id],book:seed.bookID)
            XCTAssertEqual(pick.parents.count,6)
            let final = try EntityStream.replay(peer+frames+[JSONEncoder().encode(pick)],book:seed.bookID)
            XCTAssertEqual(try EntityLedger(final).claims[id]?.outstanding,30000)
            if let month = env["CONNOR_MONTH_INTEROP"], let plans = env["CONNOR_BUDGET_INTEROP"], let votes = env["CONNOR_BUDGET_VOTES"] {
                func other(_ path:String,_ writer:String) throws -> [Data] {
                    let url = URL(fileURLWithPath:path).appendingPathComponent(writer+".json")
                    let records = try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
                    return try records.map { try $0.open(owner:"42",epoch:"1",key:key) }
                }
                var combined = peer + frames
                let budgetWinner = try EntityStream.parse(other(votes,"windows")[0],book:seed.bookID)
                for writer in ["windows","android","mac","ios","harmony","linux"] {
                    combined += try other(votes,writer)
                    combined += try other(plans,writer)
                }
                combined += try other(month,"android")
                combined += try other(month,"windows").dropFirst()
                let before = try EntityStream.replay(combined,book:seed.bookID)
                XCTAssertEqual(combined.count,31)
                XCTAssertEqual(before.conflicts.count,2)
                let inputs = combined.map { FrozenEntityEvidence.Audit.Input(record:financeID(),body:$0) }
                var audit = FrozenEntityEvidence.Audit(inputs:inputs,reviewed:nil,localChanges:[try JSONEncoder().encode(pick)])
                let half = try audit.projection(seed)
                XCTAssertThrowsError(try half.month("2024-02"))
                let second = try half.combine([budgetWinner.affected_ids[0]:budgetWinner.op_id],book:seed.bookID)
                audit.localChanges?.append(try JSONEncoder().encode(second))
                let done = try audit.projection(seed)
                XCTAssertEqual(try done.month("2024-02").operations.count,33)
                let report = try done.month("2024-02")
                XCTAssertEqual(report.totals.expense,120)
                XCTAssertEqual(report.totals.netAssets,380)
                if let folder=env["CONNOR_GRAPH_PATH"] {
                    let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
                    let material=Data(repeating:23,count:32).base64EncodedString()
                    func loadGraph(_ name:String) throws -> [Data] {
                        let bytes=try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name+".bin"))
                        return try codec.open(bytes,material:material)
                    }
                    let rows=try loadGraph("base")
                    XCTAssertEqual(Set(rows),Set(combined))
                    let source=try EntityStream.replay(rows,book:seed.bookID)
                    XCTAssertEqual(source.conflicts.count,2)
                    let decision=try source.combine([first.affected_ids[0]:first.op_id],book:seed.bookID)
                    let stage=rows+[try JSONEncoder().encode(decision)]
                    let rest=try EntityStream.replay(stage,book:seed.bookID)
                    XCTAssertEqual(rest.conflicts.count,1)
                    let winner=try rest.combine([budgetWinner.affected_ids[0]:budgetWinner.op_id],book:seed.bookID)
                    let result=try codec.seal(stage+[JSONEncoder().encode(winner)],material:material)
                    XCTAssertThrowsError(try codec.seal(rows+[rows[0]],material:material))
                    XCTAssertThrowsError(try codec.open(result,material:BackupContainer.newRecoveryMaterial()))
                    func verifyGraph(_ items:[Data]) throws {
                        XCTAssertEqual(items.count,33)
                        XCTAssertTrue(Set(rows).isSubset(of:Set(items)))
                        let view=try EntityStream.replay(items,book:seed.bookID)
                        let cut=try view.month("2024-02")
                        XCTAssertEqual(cut.totals.expense,120)
                        XCTAssertEqual(cut.totals.netAssets,380)
                        XCTAssertTrue(cut.claimSummary.contains("待收 30000"))
                        XCTAssertTrue(cut.allocations.contains(where:{ $0.contains("剩余 -20") }))
                    }
                    try verifyGraph(codec.open(result,material:material))
                    if let file=env["CONNOR_GRAPH_EXPORT"] {
                        try verifyGraph(loadGraph("windows"))
                        try result.write(to:URL(fileURLWithPath:file),options:.withoutOverwriting)
                    } else {
                        let names=["windows","mac","ios","linux","android","harmony"]
                        let copies=try names.map { name in
                            try verifyGraph(loadGraph(name))
                            return try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name+".bin"))
                        }
                        var union=try codec.reconcile(Array(copies.reversed())+copies,material:material)
                        XCTAssertEqual(union.count,43)
                        for (count,id) in [(2,budgetWinner.affected_ids[0]),(1,first.affected_ids[0])] {
                            let current=try EntityStream.replay(union,book:seed.bookID)
                            XCTAssertEqual(current.conflicts.count,count)
                            XCTAssertThrowsError(try current.month("2024-02"))
                            let options=try XCTUnwrap(current.options[id])
                            XCTAssertEqual(options.count,6)
                            let chosen=try current.combine([id:try XCTUnwrap(options.keys.sorted().first)],book:seed.bookID)
                            XCTAssertEqual(chosen.parents.count,6)
                            union.append(try JSONEncoder().encode(chosen))
                        }
                        let closed=try EntityStream.replay(union,book:seed.bookID)
                        XCTAssertEqual(try closed.month("2024-02").totals.netAssets,380)
                        let income=EntityEntry(kind:.income,date:"2024-02-29",funding:"bank",other:"salary",minor:"20")
                        union.append(try JSONEncoder().encode(income.edit(closed,journal:seed)))
                        let next=try codec.open(codec.seal(union,material:material),material:material)
                        XCTAssertEqual(next.count,46)
                        XCTAssertEqual(try EntityStream.replay(next,book:seed.bookID).month("2024-02").totals.netAssets,400)
                        XCTAssertEqual(try closed.month("2024-02").totals.netAssets,380)
                    }
                    print("Accepted portable graphs")
                }
                XCTAssertTrue(report.claimSummary.contains("待收 30000"))
                XCTAssertTrue(report.allocations.contains(where:{ $0.contains("剩余 -20") }))
            }
        }
        print("Accepted shared claim")
    }

    func testRepeatedNativeBudgetDecisions() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let votes = env["CONNOR_BUDGET_VOTES"] else { return }
        let path = try XCTUnwrap(env["CONNOR_MONTH_INTEROP"])
        let folder = try XCTUnwrap(env["CONNOR_BUDGET_INTEROP"])
        let writer = try XCTUnwrap(env["CONNOR_BUDGET_WRITER"])
        let key = SymmetricKey(data: Data(repeating: 10, count: 32))
        let writers = ["windows","android","mac","ios","linux","harmony"]
        func read(_ path: String, _ name: String) throws -> [FinanceRecord] {
            let file = URL(fileURLWithPath: path).appendingPathComponent(name+".json")
            return try JSONDecoder().decode([FinanceRecord].self, from: Data(contentsOf: file))
        }
        func edit(_ packet: FinanceRecord) throws -> EntityStream.Edit {
            try EntityStream.parse(packet.open(owner: "42",epoch: "1",key: key),book: seed.bookID)
        }
        func access(_ host: FinanceService) -> ImportSendAccess {
            ImportSendAccess(session: host.session, book: seed.bookID, signingKey: signer.publicKey.rawRepresentation,
                             enabled: true, version: 1, keys: ["1":key])
        }
        func receive(_ host: FinanceService, _ frames: [FinanceRecord], offset: Int) async throws {
            let deliveries = frames.enumerated().map { i, record in
                FinanceInbox.Delivery(cursor: String(offset+i+1), deviceId: financeID(), recordId: record.recordId, envelope: record.envelope)
            }
            let count = String(offset+frames.count)
            let page = FinanceInbox.Page(records: deliveries, nextCursor: count, highWater: count, hasMore: false)
            try await host.receivePage(scope: host.session.scope, after: String(offset), data: JSONEncoder().encode(page))
        }
        let host = try service()
        let permission = access(host)
        let plans = try writers.flatMap { try read(folder,$0) }
        XCTAssertEqual(plans.count,6)
        let entries = try read(path,"windows") + read(path,"android")
        try await receive(host, plans + Array(entries.reversed()), offset: 0)
        let mine = try edit(XCTUnwrap(read(folder,writer).first))
        let id = mine.affected_ids[0]
        let preview = try await host.prepareEntityChoice(mine.op_id,access: permission)
        XCTAssertEqual(preview.before.options[id]?.count,6)
        if let output = env["CONNOR_VOTE_EXPORT"] {
            let packet = try await host.confirmEntity(preview.ticket,access: permission)
            XCTAssertEqual(try edit(packet).parents.count,6)
            try JSONEncoder().encode([packet]).write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
            print("Accepted native decision export")
            return
        }
        let decisions = try writers.flatMap { try read(votes,$0) }
        XCTAssertEqual(decisions.count,6)
        try await receive(host, Array(decisions.reversed()),offset:13)
        do { _ = try await host.confirmEntity(preview.ticket,access: permission); XCTFail() } catch {}
        await host.lock()
        let next = try service()
        let grant = access(next)
        let state = try await next.inspectEntities(grant)
        XCTAssertEqual(state.options[id]?.count,6)
        XCTAssertThrowsError(try EntityLedger(state))
        let draft = try await next.beginReviewedBackup(includingOriginals: true, access: grant)
        let archive = try await next.confirmLocalBackup(id: draft.id, reentered: draft.material)
        let lab = try WritableBranches(session: next.session, root: root.appendingPathComponent("choices"), master: master, book: seed.bookID)
        let stage = try await lab.prepare(archive, material: draft.material)
        try await lab.confirm(stage.token)
        let winner = try edit(decisions[0]).op_id
        let original = try await lab.localSummary()
        XCTAssertTrue(original.contains(winner))
        do { _ = try await lab.prepareLocalDecision([id:mine.op_id]); XCTFail() } catch {}
        let local = try await lab.prepareLocalDecision([id:winner])
        XCTAssertTrue(local.detail.contains("剩余 -20"))
        try await lab.confirmLocal(local.token)
        let branch = try await lab.current()
        let copy = try await branch.beginLocalBackup(includingOriginals: true)
        let updated = try await branch.confirmLocalBackup(id: copy.id,reentered: copy.material)
        let prior = try await lab.prepare(archive, material: draft.material)
        try await lab.confirm(prior.token)
        let unchanged = try await lab.localSummary()
        XCTAssertEqual(unchanged,original)
        let rollback = try await lab.prepareRollback(material: draft.material)
        try await lab.confirm(rollback.token)
        let restored = try await lab.prepare(updated,material: copy.material)
        try await lab.confirm(restored.token)
        let text = try await lab.localSummary()
        XCTAssertTrue(text.contains("剩余 -20"))
        try await lab.close()
        let choice = try await next.prepareEntityChoice(winner,access: grant)
        let selected = try await next.confirmEntity(choice.ticket,access: grant)
        XCTAssertEqual(try edit(selected).parents.count,6)
        await next.lock()
        let last = try service()
        let final = try await last.inspectEntities(access(last))
        XCTAssertEqual(try EntityLedger(final).budgets["food"]?.first?.remaining,-20)
        print("Accepted six native decisions")
        if let natural = env["CONNOR_NATURAL_INTEROP"] {
            let mappings = try writers.flatMap { try read(natural,$0) }
            let mapping = try edit(mappings[0])
            let wallet = mapping.affected_ids[0]
            let directory = root.appendingPathComponent("mixed")
            let second = try service(at: root.appendingPathComponent("mixed-origin"))
            let frames = mappings + decisions + plans + entries
            try await receive(second,frames,offset:0)
            let secondGrant = access(second)
            let combined = try await second.beginReviewedBackup(includingOriginals:true, access:secondGrant)
            let bundle = try await second.confirmLocalBackup(id:combined.id,reentered:combined.material)
            let box = try WritableBranches(session: second.session, root: directory, master: master, book: seed.bookID)
            let restored = try await box.prepare(bundle, material: combined.material)
            try await box.confirm(restored.token)
            do { _ = try await box.prepareLocalDecision([id:winner,wallet:mapping.op_id]); XCTFail() } catch {}
            let firstPick = try await box.prepareLocalDecision([wallet:mapping.op_id])
            try await box.confirmLocal(firstPick.token)
            do { _ = try await box.prepareLocalMonth("2024-02"); XCTFail() } catch {}
            try await box.close()
            let again = try WritableBranches(session: second.session, root: directory, master: master, book: seed.bookID)
            let remaining = try await again.localSummary()
            XCTAssertTrue(remaining.contains(winner))
            let budgetPick = try await again.prepareLocalDecision([id:winner])
            try await again.confirmLocal(budgetPick.token)
            let resolved = try await again.localSummary()
            XCTAssertTrue(resolved.contains("→ bank"))
            XCTAssertTrue(resolved.contains("剩余 -20"))
            let month = try await again.prepareLocalMonth("2024-02")
            try await again.confirmLocal(month.token)
            let originalState = try await second.inspectEntities(secondGrant)
            XCTAssertEqual(originalState.conflicts.count,2)
            try await again.close()
            print("Accepted mixed recovery")
        }
    }

    func testBudgetPeerExchange() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CONNOR_MONTH_INTEROP"] else { return }
        let key = SymmetricKey(data: Data(repeating: 10, count: 32))
        func load(_ folder: String, _ name: String) throws -> [Data] {
            let file = URL(fileURLWithPath: folder).appendingPathComponent(name+".json")
            let frames = try JSONDecoder().decode([FinanceRecord].self, from: Data(contentsOf: file))
            return try frames.map { try $0.open(owner: "42", epoch: "1", key: key) }
        }
        let first = try load(path,"windows")
        let next = try load(path,"android")
        let book = seed.bookID
        let view = try EntityStream.replay(first, book: book)
        func create(_ amount: String) throws -> Data {
            try JSONEncoder().encode(EntityEntry.budget(view, book: book, fields: ["food","2024-02","positive","80",amount,"100"]))
        }
        let own = try create(env["CONNOR_BUDGET_WRITER"] == "ios" ? "150" : "140")
        guard let folder = env["CONNOR_BUDGET_INTEROP"] else { return }
        let original = try XCTUnwrap(load(folder,"windows").first)
        let selected = try EntityStream.parse(original,book: book)
        let baseline = try EntityStream.replay(first+[original],book: book)
        let rename = try EntityEntry(kind:.expenseClass,funding:"food",other:"用餐").edit(baseline,journal:seed)
        let renamedRows = first + [original,try JSONEncoder().encode(rename)]
        let renamed = try EntityStream.replay(renamedRows,book:book)
        let amended = try EntityEntry.budget(renamed,book:book,fields:["food","2024-02","none","90","200"])
        XCTAssertEqual(amended.dependencies.count,2)
        let refreshed = try EntityStream.replay(renamedRows+[JSONEncoder().encode(amended)],book:book)
        XCTAssertEqual(try EntityLedger(refreshed).budgets["food"]?.first?.remaining,140)
        let budgets = try XCTUnwrap(EntityLedger(baseline).budgets["food"])
        XCTAssertEqual(budgets[0].remaining,40)
        XCTAssertEqual(budgets[1].available,140)
        let update = try EntityEntry.budget(baseline, book: book, fields: ["food","2024-02","none","90","200"])
        XCTAssertEqual(update.parents,[selected.op_id])
        let after = try EntityStream.replay(first+[original,JSONEncoder().encode(update)],book: book)
        XCTAssertEqual(try EntityLedger(after).budgets["food"]?.first?.remaining,140)
        var inputs = [original]
        if let output = env["CONNOR_BUDGET_EXPORT"] {
            let record = try FinanceRecord.seal(own,owner: "42",epoch: "1",version: "1",key: key)
            try JSONEncoder().encode([record]).write(to: URL(fileURLWithPath: output),options: .withoutOverwriting)
            inputs.append(own)
        } else {
            for writer in ["mac","ios","linux","harmony","android"] {
                inputs += try load(folder,writer)
            }
            XCTAssertEqual(inputs.count,6)
        }
        let all = inputs + next + first
        let disputed = try EntityStream.replay(all,book: book)
        XCTAssertEqual(disputed.conflicts.count,1)
        XCTAssertThrowsError(try EntityLedger(disputed))
        let id = selected.affected_ids[0]
        XCTAssertEqual(disputed.options[id]?.count,inputs.count)
        let chosen = try disputed.combine([id:selected.op_id],book: book)
        let resolved = try EntityStream.replay([JSONEncoder().encode(chosen)]+all,book: book)
        let rows = try XCTUnwrap(EntityLedger(resolved).budgets["food"])
        XCTAssertEqual(rows[0].remaining,-20)
        XCTAssertTrue(rows[0].hit)
        XCTAssertEqual(rows[1].available,100)
        print("Accepted budget writers",inputs.count)
    }

    func testMonthlyPeerEvidence() async throws {
        guard let path = ProcessInfo.processInfo.environment["CONNOR_MONTH_INTEROP"] else { return }
        let key = SymmetricKey(data: Data(repeating: 10, count: 32))
        var offset = 0
        let period = "2024-02"
        for writer in ["windows","android"] {
            let host = try service()
            let access = ImportSendAccess(session: host.session, book: seed.bookID, signingKey: signer.publicKey.rawRepresentation,
                                          enabled: true, version: 1, keys: ["1":key])
            let data = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent(writer + ".json"))
            let frames = try JSONDecoder().decode([FinanceRecord].self, from: data)
            XCTAssertEqual(frames.count, offset == 0 ? 5 : 2)
            let peer = financeID()
            let deliveries = frames.reversed().enumerated().map { i, record in
                FinanceInbox.Delivery(cursor: String(offset+i+1), deviceId: peer, recordId: record.recordId, envelope: record.envelope)
            }
            let count = String(offset+frames.count)
            if offset==5 {
                let interrupted=FinanceInbox.Page(records:[deliveries[0]],nextCursor:"6",highWater:count,hasMore:true)
                try await host.receivePage(scope:host.session.scope,after:"5",data:JSONEncoder().encode(interrupted))
                let saved=try await host.browseSavedMonths(period,access:access)
                XCTAssertTrue(saved.catchingUp)
                XCTAssertEqual(saved.versions.count,1)
                XCTAssertEqual(saved.versions.first?.totals.netAssets,440)
                do { _=try await host.monthHistory(period,access:access);XCTFail() } catch FinanceError.denied {}
                do { _=try await host.prepareMonth(period,access:access);XCTFail() } catch FinanceError.denied {}
            }
            let page = FinanceInbox.Page(records: offset==5 ? [deliveries[1]] : deliveries, nextCursor: count, highWater: count, hasMore: false)
            try await host.receivePage(scope: host.session.scope, after: offset==5 ? "6" : String(offset), data: JSONEncoder().encode(page))
            offset += frames.count
            let next = try await host.prepareMonth(period, access: access)
            try await host.confirmMonth(next.ticket, access: access)
            let history = try await host.monthHistory(period, access: access)
            XCTAssertEqual(history.first?.totals.expense, 60)
            XCTAssertEqual(history.first?.totals.netAssets, 440)
            if offset == 7 {
                XCTAssertEqual(history.count, 2)
                XCTAssertEqual(history.last?.totals.expense, 120)
                XCTAssertEqual(history.last?.totals.netAssets, 380)
                XCTAssertEqual(history.last?.changes(from: history.first).count, 2)
                XCTAssertEqual(history[0].contributions[.expense]?.map(\.amount).sorted(), [-40,100])
                XCTAssertEqual(history[1].contributions[.expense]?.map(\.amount), [120])
                XCTAssertEqual(history[1].contributions[.net]?.map(\.amount).sorted(), [-120,500])
                let draft = try await host.beginReviewedBackup(includingOriginals: true, access: access)
                let archive = try await host.confirmLocalBackup(id: draft.id, reentered: draft.material)
                let lab = try WritableBranches(session: host.session, root: root.appendingPathComponent("recovery"),
                                               master: master, book: seed.bookID)
                let stage = try await lab.prepare(archive, material: draft.material)
                try await lab.confirm(stage.token)
                let active = try await lab.current()
                let copy = try await active.beginLocalBackup()
                let bytes = try await active.confirmLocalBackup(id: copy.id, reentered: copy.material)
                let payload = try JSONDecoder().decode(AppleBackup.self, from: BackupContainer.open(bytes, material: copy.material))
                let audit = try XCTUnwrap(payload.frozen?.audit)
                let view = try audit.projection(seed)
                let cuts = try XCTUnwrap(audit.monthCuts?[period])
                XCTAssertEqual(try view.months(period, cuts: cuts, book: seed.bookID), history)
                XCTAssertThrowsError(try view.months(period, cuts: [cuts[1],cuts[0]], book: seed.bookID))
                try await lab.close()
                print("Accepted monthly peer evidence")
            }
            await host.lock()
        }
    }

    func testIndependentNaturalKeyExchange() async throws {
        let env = ProcessInfo.processInfo.environment
        let local = try service()
        let key = SymmetricKey(data: Data(repeating: 10, count: 32))
        let access = ImportSendAccess(session: local.session, book: seed.bookID, signingKey: signer.publicKey.rawRepresentation,
                                      enabled: true, version: 1, keys: ["1":key])
        func load(_ file: URL) throws -> FinanceRecord {
            let records = try JSONDecoder().decode([FinanceRecord].self, from: Data(contentsOf: file))
            guard records.count == 1 else { throw FinanceError.invalid }
            return records[0]
        }
        let base: FinanceRecord
        if let path = env["CONNOR_NATURAL_BASE"] { base = try load(URL(fileURLWithPath: path)) }
        else {
            let setup = try EntityEntry(kind: .setup).edit(EntityStream(), journal: seed)
            base = try FinanceRecord.seal(JSONEncoder().encode(setup), owner: "42", epoch: "1", version: "1", key: key)
        }
        var batch = [FinanceRecord]()
        if let path = env["CONNOR_NATURAL_INTEROP"] {
            for name in ["windows","android","linux","harmony","mac","ios"] {
                batch.append(try load(URL(fileURLWithPath: path).appendingPathComponent(name + ".json")))
            }
        }
        let deliveries = (Array(batch.reversed()) + [base]).enumerated().map { i, record in
            FinanceInbox.Delivery(cursor: String(i+1), deviceId: financeID(), recordId: record.recordId, envelope: record.envelope)
        }
        let count = String(deliveries.count)
        let page = FinanceInbox.Page(records: deliveries, nextCursor: count, highWater: count, hasMore: false)
        try await local.receivePage(scope: local.session.scope, after: "0", data: JSONEncoder().encode(page))
        if let selected = batch.first {
            let op = try EntityStream.parse(selected.open(owner: "42", epoch: "1", key: key), book: seed.bookID)
            let view = try await local.inspectEntities(access)
            XCTAssertEqual(view.conflicts.count, 1)
            XCTAssertEqual(view.options[op.affected_ids[0]]?.count, 6)
            let draft = try await local.prepareEntityChoice(op.op_id, access: access)
            _ = try await local.confirmEntity(draft.ticket, access: access)
            let ledger = try EntityLedger(await local.inspectEntities(access))
            XCTAssertEqual(ledger.mappings["wallet"], "bank")
            print("Accepted six natural writers")
        } else {
            let target = env["CONNOR_NATURAL_WRITER"] == "ios" ? "cash" : "bank"
            let draft = try await local.prepareSharedEntry(.init(kind: .mapping, funding: "wallet", other: target), access: access)
            let record = try await local.confirmEntity(draft.ticket, access: access)
            let ledger = try EntityLedger(await local.inspectEntities(access))
            XCTAssertEqual(ledger.mappings["wallet"], target)
            if let path = env["CONNOR_NATURAL_EXPORT"] {
                try JSONEncoder().encode([record]).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            }
        }
    }

    func testConcurrentNaturalKeysAndLegacyMappings() throws {
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"preference","book"),"6489ed8b-5e88-4a5c-96b9-66d192b2e8cc")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"account","bank"),"4794b51d-14e5-4ca4-b7b7-c11648724dc8")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"account","cash"),"d6da7aaa-c088-47e2-bd9a-35fc8506c9db")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"category","food"),"196232cb-505b-4dd3-b1e6-8c2f8640fb69")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"category","salary"),"7279f968-4dcc-4904-a9b0-d48bcdc40063")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"mapping","wallet"),"030e1027-3986-4463-a798-7249a17449d3")
        XCTAssertEqual(try EntityEntry.identity(seed.bookID,"rule","商户甲"),"7f6226f7-64ed-455a-b0bc-2698ef65e156")
        let setup = EntityEntry(kind: .setup)
        let a = try setup.edit(EntityStream(), journal: seed)
        let b = try setup.edit(EntityStream(), journal: seed)
        XCTAssertEqual(a.affected_ids, b.affected_ids)
        XCTAssertNotEqual(a.op_id, b.op_id)
        func replay(_ edits: [EntityStream.Edit]) throws -> EntityStream {
            try EntityStream.replay(edits.map { try JSONEncoder().encode($0) }, book: seed.bookID)
        }
        let conflict = try replay([b,a])
        XCTAssertEqual(conflict.conflicts.count, 5)
        let state = try replay([a])
        let left = try EntityEntry(kind: .mapping, funding: "wallet", other: "bank").edit(state, journal: seed)
        let right = try EntityEntry(kind: .mapping, funding: "wallet", other: "cash").edit(state, journal: seed)
        let mixed = try replay([right,a,left])
        XCTAssertEqual(mixed.conflicts.count, 1)
        XCTAssertThrowsError(try EntityLedger(mixed))
        let old = financeID()
        let legacy = EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: seed.bookID, op_id: financeID(),
            command_id: financeID(), kind: "entity.write", affected_ids: [old], parents: [], dependencies: [a.op_id],
            body: .init(changes: [[old,"mapping","",left.body.changes[0][3]]]))
        let change = try EntityEntry(kind: .mapping, funding: "wallet", other: "cash").edit(replay([legacy,a]), journal: seed)
        XCTAssertEqual(change.affected_ids, [old])
    }

    func testSharedChartLinksAndStaleMaintenance() async throws {
        let local = try service(), access = grant(local)
        func save(_ input: EntityEntry) async throws {
            let draft = try await local.prepareSharedEntry(input, access: access)
            _ = try await local.confirmEntity(draft.ticket, access: access)
        }
        try await save(.init(kind: .setup))
        let before = try await local.inspectEntities(access)
        try await save(.init(kind: .liability, funding: "card", other: "信用卡"))
        let link = EntityEntry(kind: .mapping, funding: "wallet", other: "card")
        do { _ = try await local.prepareSharedEntry(link, access: access, displayed: before); XCTFail() } catch {}
        try await save(link)
        try await save(.init(kind: .rule, funding: "shop", other: "food"))
        let close = EntityEntry(kind: .liability, funding: "card", other: "旧卡", archived: true)
        do { try await save(close); XCTFail() } catch {}
        do { try await save(.init(kind: .asset, funding: "card", other: "旧卡")); XCTFail() } catch {}
        try await save(.init(kind: .mapping, funding: "wallet", other: "bank"))
        try await save(close)
        let ledger = try EntityLedger(await local.inspectEntities(access))
        XCTAssertTrue(ledger.archived.contains("card"))
        XCTAssertEqual(ledger.mappings["wallet"], "bank")
        XCTAssertEqual(ledger.rules["shop"], "food")
    }

    func testProtectedSharedEntriesFromEmptyChart() async throws {
        let local = try service(), access = grant(local)
        let setup = try await local.prepareSharedEntry(.init(kind: .setup), access: access)
        await local.cancelEntity(setup.ticket)
        do { _ = try await local.confirmEntity(setup.ticket, access: access); XCTFail() } catch {}
        let again = try await local.prepareSharedEntry(.init(kind: .setup), access: access)
        _ = try await local.confirmEntity(again.ticket, access: access)
        func add(_ kind: EntityEntry.Kind, _ other: String, _ minor: String, _ id: String = "") async throws -> String {
            let entry = EntityEntry(kind: kind, date: "2024-02-29", funding: "bank", other: other, minor: minor, original: id)
            let draft = try await local.prepareSharedEntry(entry, access: access)
            let key = try XCTUnwrap(draft.after.values.keys.first { draft.before.values[$0] == nil })
            _ = try await local.confirmEntity(draft.ticket, access: access)
            return key
        }
        let id = try await add(.expense,"food","100")
        _ = try await add(.income,"salary","500")
        _ = try await add(.transfer,"cash","50")
        let refundID = try await add(.refund,"food","40",id)
        do { _ = try await add(.refund,"food","61",id); XCTFail() } catch {}
        do { _ = try await add(.income,"food","5"); XCTFail() } catch {}
        let view = try await local.inspectEntities(access)
        let ledger = try EntityLedger(view)
        XCTAssertEqual(ledger.totals.expense, 60)
        XCTAssertEqual(ledger.totals.netAssets, 440)
        XCTAssertEqual(ledger.totals.balances["cash"], 50)
        let period = "2024-02"
        let first = try await local.prepareMonth(period, access: access)
        try await local.confirmMonth(first.ticket, access: access)
        do { _ = try await local.prepareMonth(period, access: access); XCTFail() } catch {}
        let stale = try await local.prepareMonth("2024-03", access: access)
        for entry in [EntityEntry(kind: .void, original: refundID), EntityEntry(kind: .amend, minor: "120", original: id)] {
            let update = try await local.prepareSharedEntry(entry, access: access)
            _ = try await local.confirmEntity(update.ticket, access: access)
        }
        do { try await local.confirmMonth(stale.ticket, access: access); XCTFail() } catch {}
        let next = try await local.prepareMonth(period, access: access)
        try await local.confirmMonth(next.ticket, access: access)
        let history = try await local.monthHistory(period, access: access)
        XCTAssertEqual(history.map { $0.totals.expense }, [60,120])
        let ask=ProtectedMonthQuestion()
        let ticket=try await ask.prepare(.live(local,access),report:history[0],version:1,metric:.refunds,page:1)
        let answer=try await ask.answer(ticket)
        XCTAssertTrue(answer.contains("food · 退款 40"))
        XCTAssertTrue(try answer.contains("原单 "+id+" · 版本 "+(try XCTUnwrap(view.values[id]?.operation))))
        do { _=try await ask.answer(ticket); XCTFail() } catch {}
        XCTAssertTrue(try ProtectedMonthQuestion.refundAmount(history[1],page:0).contains("\n0（"))
        XCTAssertThrowsError(try ProtectedMonthQuestion.refundAmount(history[0],page:2))
        XCTAssertEqual(history.map { $0.totals.netAssets }, [440,380])
        XCTAssertEqual(history[1].changes(from: history[0]), [id,refundID].sorted())
        let untouched = try await local.snapshot()
        XCTAssertTrue(untouched.history.isEmpty)
    }

    private func verifySplitSubscription(_ records:[FinanceInbox.Delivery],_ key:SymmetricKey,_ input:EntityEntry) throws {
        var packets=try records.compactMap { row -> Data? in
            let raw=try FinanceRecord(recordId:row.recordId,envelope:row.envelope).open(owner:"42",epoch:"1",key:key)
            let object=try JSONSerialization.jsonObject(with:raw) as? [String:Any]
            return (object?["kind"] as? String)?.hasPrefix("entity.") == true ? raw : nil
        }
        func view() throws -> EntityStream { try EntityStream.replay(packets,book:seed.bookID) }
        func append(_ edit:EntityStream.Edit) throws { packets.append(try JSONEncoder().encode(edit)) }
        let split=try input.edit(view(),journal:seed)
        try append(split)
        let id=split.affected_ids[0], fields=["splitbill","2024-03","31","38"]
        let plan=try EntityDue.revise(view(),fields+["open"])
        try append(plan)
        func due() throws -> EntityDue { try XCTUnwrap(EntityLedger(view()).dues[plan.affected_ids[0]]) }
        try append(EntityDue.revise(view(),fields+["paid",id]))
        XCTAssertFalse(try due().suspended)
        try append(EntityEntry(kind:.amend,other:"food=29,fees=9",minor:"38",original:id).edit(view(),journal:seed))
        XCTAssertTrue(try due().suspended)
        let stale=try view().month("2024-03")
        XCTAssertThrowsError(try ProtectedMonthQuestion.unpaidAmount(stale,page:0))
        try append(EntityDue.revise(view(),fields+["paid",id]))
        XCTAssertFalse(try due().suspended)
        try append(EntityEntry(kind:.amend,other:"food=31,fees=9",minor:"40",original:id).edit(view(),journal:seed))
        XCTAssertTrue(try due().suspended)
        XCTAssertThrowsError(try EntityDue.revise(view(),fields+["paid",id]))
        try append(EntityDue.revise(view(),fields+["open"]))
        XCTAssertEqual(try due().fields.last,"open")
        func refund(_ code:String,_ amount:String) throws {
            try append(EntityEntry(kind:.refund,date:"2024-04-01",funding:"bank",other:code,minor:amount,original:id).edit(view(),journal:seed))
        }
        try refund("food","12")
        try refund("fees","9")
        let old=try view().month("2024-04")
        try refund("food","19")
        let latest=try view().month("2024-04")
        XCTAssertTrue(try ProtectedMonthQuestion.refundAmount(latest,page:0).contains("\n40（"))
        XCTAssertTrue(try ProtectedMonthQuestion.refundAmount(old,page:0).contains("\n21（"))
        XCTAssertTrue(try ProtectedMonthQuestion.refundAmount(old,page:1).contains("fees · 退款 9"))
        XCTAssertEqual(TrendSnapshot.share(2,total:3),6666)
        XCTAssertTrue(old.weekly[0].categories.joined().contains("非正净额不计占比"))
        XCTAssertEqual(try EntityStream.Month.previous("2024-01"),"2023-12")
        let leap=try view().month("2024-03")
        XCTAssertTrue(try leap.comparison("2024-03-31")[2].contains("2024-02-29"))
        XCTAssertTrue(try view().month("2023-03").comparison("2023-03-31")[2].contains("2023-02-28"))
        XCTAssertThrowsError(try leap.comparison("2024-04-01"))
        XCTAssertThrowsError(try leap.comparison("2024-03-32"))
        XCTAssertTrue(try old.comparison("2024-04-01")[1].contains("费用 -21"))
        XCTAssertTrue(try latest.comparison("2024-04-01")[1].contains("费用 -40"))
        XCTAssertEqual(old.daily.count,30)
        XCTAssertEqual(old.daily.first?.expense,-21)
        XCTAssertEqual(latest.weekly.count,5)
        XCTAssertEqual(latest.weekly.first?.expense,-40)
        XCTAssertEqual(latest.weekly.last?.end,"2024-04-30")
        XCTAssertEqual(latest.weekly.last?.expense,0)
        XCTAssertTrue(latest.weekly[0].categories.joined().contains("food · 费用 -31"))
        for row in old.refunds { XCTAssertTrue(old.daily[0].categories.joined().contains(row.operation)) }
        XCTAssertTrue(try view().month("2024-03").refunds.isEmpty)
    }

    func testOfflinePreviousEpoch() async throws {
        guard let dir=ProcessInfo.processInfo.environment["CONNOR_DELIVERY_READ"] else { throw XCTSkip() }
        for name in ["mac","ios","android","harmony","windows","linux"] {
            try await verifyPrior(URL(fileURLWithPath:dir).appendingPathComponent(name+".bin"))
        }
    }
    func testOrdinaryAndSixFrozenHistories() async throws {
        guard let dir=ProcessInfo.processInfo.environment["CONNOR_DELIVERY_READ"] else { throw XCTSkip() }
        let host=try service()
        let row=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",3800),Entry("bank",-3800)])
        let command=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,changes:[Revision(txID:row.id,parent:nil,replacement:row)])
        let pending=try await host.preparePostingForSending(command,access:grant(host))
        let op=try await host.confirmFromNativeView(pending)
        let proof=Data("synthetic ordinary file".utf8)
        let doc=try await host.prepareOriginal(proof)
        try await host.confirmOriginal(doc.id)
        let draft=try await host.beginLocalBackup(includingOriginals:true)
        let ordinary=try await host.confirmLocalBackup(id:draft.id,reentered:draft.material)
        let material=Data(repeating:33,count:32).base64EncodedString()
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        for name in ["mac","ios","android","harmony","windows","linux"] {
            let bytes=try Data(contentsOf:URL(fileURLWithPath:dir).appendingPathComponent(name+".bin"))
            let expected=try codec.readFrozen(bytes,material:material)
            let path=root.appendingPathComponent(financeID())
            let lab=try WritableBranches(session:host.session,root:path,master:master,book:seed.bookID)
            do { _=try await lab.prepareJoint(ordinary,material:draft.material,history:bytes,historyMaterial:draft.material);XCTFail() } catch {}
            let preview=try await lab.prepareJoint(ordinary,material:draft.material,history:bytes,historyMaterial:material)
            XCTAssertEqual(preview.summary.pendingOperations,[op])
            XCTAssertEqual(preview.summary.frozenCount,3)
            XCTAssertEqual(preview.summary.frozenVerified,1)
            XCTAssertEqual(preview.summary.frozenAwaiting,1)
            try await lab.confirm(preview.token)
            let edit=try await lab.prepareLocal(.init(kind:.expense,date:"2024-04-08",funding:"bank",other:"food",minor:"2"))
            try await lab.confirmLocal(edit.token)
            let copy=try await lab.current()
            let export=try await copy.beginLocalBackup(includingOriginals:true)
            let full=try await copy.confirmLocalBackup(id:export.id,reentered:export.material)
            do { _=try await lab.prepareJoint(full,material:export.material,history:bytes,historyMaterial:material);XCTFail() } catch {}
            let other=try await lab.prepare(ordinary,material:draft.material)
            try await lab.confirm(other.token)
            let back=try await lab.prepareRollback(material:draft.material)
            try await lab.confirm(back.token)
            try await lab.close()
            let reopened=try WritableBranches(session:host.session,root:path,master:master,book:seed.bookID)
            let child=try await reopened.current()
            let state=try await child.snapshot()
            let original=try await child.readOriginal(doc.id)
            XCTAssertEqual(try state.summary().expense,3800)
            XCTAssertEqual(state.pendingSeal,[op])
            XCTAssertEqual(original,proof)
            let again=try await reopened.exportGraphs(material:export.material,includeFrozen:true)
            let frozen=try codec.readFrozen(again,material:export.material)
            XCTAssertEqual(frozen.history.rows.count,204)
            XCTAssertEqual(frozen.history.cuts,expected.history.cuts)
            XCTAssertEqual(frozen.packets,expected.packets)
            XCTAssertEqual(frozen.receipts,expected.receipts)
            try await reopened.close()
        }
        print("Joint six-way writable restore passed")
    }

    private func verifyPrior(_ url:URL) async throws {
        let file=try Data(contentsOf:url)
        let material=Data(repeating:33,count:32).base64EncodedString()
        let host=try service(epoch:"2",at:root.appendingPathComponent(financeID()))
        let command=try ManualPosting(kind:.expense,funding:"bank",date:"2026-12-14",
                                      lines:[.init(account:"food",minor:"17")]).command(in:seed)
        let commit=try await host.prepare(command)
        _=try await host.confirmFromNativeView(commit)
        let current=try WritableBranches(session:host.session,root:root.appendingPathComponent(financeID()),master:master,book:seed.bookID)
        for (epoch,consent) in [("2",true),("3",true),("1",false),("01",true)] {
            do { _=try await current.openPrior(epoch,consent:consent);XCTFail() } catch FinanceError.denied {}
        }
        do { _=try await current.prepareGraphs([file],material:material,template:seed,includeFrozen:true);XCTFail() } catch {}
        let prior=try await current.openPrior("1",consent:true)
        do { _=try await prior.prepare(file,material:material);XCTFail() } catch FinanceError.denied {}
        var broken=file
        broken[broken.count-1] ^= 1
        do { _=try await prior.prepareGraphs([broken],material:material,template:seed,includeFrozen:true);XCTFail() } catch {}
        let preview=try await prior.prepareGraphs([file],material:material,template:seed,includeFrozen:true)
        try await prior.confirm(preview.token)
        let next=try await prior.prepareLocal(EntityEntry(kind:.expense,date:"2024-04-08",funding:"bank",other:"food",minor:"2"))
        try await prior.confirmLocal(next.token)
        try await prior.close()
        let lab=try await current.openPrior("1",consent:true)
        do { _=try await lab.compareDeliveries(source:host,access:grant(host));XCTFail() } catch FinanceError.denied {}
        let fresh=BackupContainer.newRecoveryMaterial()
        do { _=try await lab.exportGraphs(material:fresh);XCTFail() } catch FinanceError.denied {}
        let result=try await lab.exportGraphs(material:fresh,includeFrozen:true)
        let codec=EntityArchive(owner:host.session.scope.owner,epoch:"1",book:seed.bookID)
        let snapshot=try codec.readFrozen(result,material:fresh)
        let original=try codec.readFrozen(file,material:material)
        XCTAssertEqual(snapshot.history.rows.count,204)
        XCTAssertEqual(snapshot.history.imports,original.history.imports)
        XCTAssertEqual(snapshot.history.cuts,original.history.cuts)
        XCTAssertEqual(snapshot.packets,original.packets)
        XCTAssertEqual(snapshot.receipts,original.receipts)
        do { _=try await current.prepareGraphs([result],material:fresh,template:seed,includeFrozen:true);XCTFail() } catch {}
        let live=try await host.snapshot()
        XCTAssertEqual(live.history.count,1)
        XCTAssertEqual(try live.summary().expense,17)
        host.session.revoke()
        do { _=try await lab.localSummary();XCTFail() } catch FinanceError.locked {}
        try await lab.close()
        try await current.close()
    }

    private func verifyHistoricalDelivery(_ bytes:Data,_ second:SymmetricKey) async throws {
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let material=Data(repeating:33,count:32).base64EncodedString()
        let snapshot=try codec.readFrozen(bytes,material:material)
        XCTAssertEqual(snapshot.packets.count,3)
        XCTAssertEqual(snapshot.history.rows.count,203)
        XCTAssertEqual(snapshot.history.imports.count,4)
        XCTAssertEqual(snapshot.history.cuts["2024-03"]?.first?.count,152)
        XCTAssertEqual(snapshot.history.cuts["2024-04"]?.first?.count,203)
        for packet in snapshot.packets {
            let body=try packet.open(owner:"42",epoch:"1",key:second)
            XCTAssertTrue(snapshot.history.rows.contains(body))
            XCTAssertEqual(try EntityStream.parse(body,book:seed.bookID).parents.count,6)
        }
        let directory=root.appendingPathComponent(financeID())
        let host=try service(at:root.appendingPathComponent(financeID()))
        let lab=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        do { _=try await lab.prepareGraphs([bytes,bytes],material:material,template:seed,includeFrozen:true);XCTFail() }
        catch FinanceError.invalid {}
        for _ in 0..<2 {
            let preview=try await lab.prepareGraphs([bytes],material:material,template:seed,includeFrozen:true)
            XCTAssertEqual(preview.summary.frozenVerified,1)
            XCTAssertEqual(preview.summary.frozenAwaiting,1)
            try await lab.confirm(preview.token)
        }
        var broken=bytes
        broken[broken.count-1] ^= 1
        do { _=try await lab.prepareGraphs([broken],material:material,template:seed,includeFrozen:true);XCTFail() } catch {}
        let fresh=Data(repeating:34,count:32).base64EncodedString()
        do { _=try await lab.prepareGraphs([bytes],material:fresh,template:seed,includeFrozen:true);XCTFail() } catch {}
        let next=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-04-08",funding:"bank",other:"food",minor:"2"))
        try await lab.confirmLocal(next.token)
        try await lab.close()
        let reopened=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        do { _=try await reopened.exportGraphs(material:fresh);XCTFail() } catch FinanceError.denied {}
        for count in [203,204] {
            let swap=try await reopened.prepareRollback(material:material)
            try await reopened.confirm(swap.token)
            let output=try await reopened.exportGraphs(material:fresh,includeFrozen:true)
            let current=try codec.readFrozen(output,material:fresh)
            XCTAssertEqual(current.packets,snapshot.packets)
            XCTAssertEqual(current.receipts,snapshot.receipts)
            XCTAssertEqual(current.history.rows.count,count)
            XCTAssertTrue(Set(snapshot.history.rows).isSubset(of:Set(current.history.rows)))
            XCTAssertEqual(current.history.imports,snapshot.history.imports)
            XCTAssertEqual(current.history.cuts,snapshot.history.cuts)
            let state=try current.history.audit(seed).projection(seed)
            XCTAssertEqual(try EntityLedger(state).totals.knownAssets,count==203 ? 72:70)
        }
        try await reopened.close()
        await host.lock()
        print("Historical delivery restored")
    }

    private func verifyThreeDeliveries(_ host:FinanceService,_ grant:ImportSendAccess,_ path:URL,
        _ rows:[FinanceInbox.Delivery],_ votes:[FinanceRecord],_ first:SymmetricKey,_ second:SymmetricKey) async throws {
        let server=Server()
        await server.replaceHistory(rows.map { FinanceRecord(recordId:$0.recordId,envelope:$0.envelope) })
        let cancelled=try await host.reviewEntityDelivery(limit:3,access:grant)
        await host.cancelEntityDelivery(cancelled.ticket)
        let blocked=SyntheticFinancePull(scope:host.session.scope,signer:signer) { _ in XCTFail();throw FinanceError.denied }
        do { _=try await host.deliverReviewed(cancelled.ticket,access:grant,transport:blocked);XCTFail() } catch FinanceError.stale {}
        let draft=try await host.reviewEntityDelivery(limit:3,access:grant)
        XCTAssertEqual(draft.records,votes.map { $0.recordId })
        let link=SyntheticFinancePull(scope:host.session.scope,signer:signer) { try await server.transport($0) }
        await server.interruptAfterAccepting()
        do { _=try await host.deliverReviewed(draft.ticket,access:grant,transport:link);XCTFail() } catch is CancellationError {}
        await host.lock()
        let next=try service(at:path)
        let access=ImportSendAccess(session:next.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
            enabled:true,version:2,keys:["1":first,"2":second])
        let relay=SyntheticFinancePull(scope:next.session.scope,signer:signer) { try await server.transport($0) }
        do { _=try await next.deliverReviewed(draft.ticket,access:access,transport:relay);XCTFail() } catch FinanceError.stale {}
        for limit in [1,2] {
            let review=try await next.reviewEntityDelivery(limit:limit,access:access)
            let count=try await next.deliverReviewed(review.ticket,access:access,transport:relay)
            XCTAssertEqual(count,limit)
        }
        let sent=await server.offered
        XCTAssertEqual(sent,votes)
        let inbox=try await next.inboxSnapshot()
        XCTAssertEqual(inbox.received,213)
        XCTAssertTrue((inbox.pendingEntities?[seed.bookID] ?? []).isEmpty)
        let view=try await next.inspectEntities(access)
        XCTAssertEqual(view.history.count,203)
        XCTAssertEqual(view.originalOffers.count,1)
        XCTAssertEqual(try view.verifiedImports?.reviewedTotal(view),100)
        let totals=try EntityLedger(view).totals
        XCTAssertEqual(totals.knownAssets,72)
        XCTAssertEqual(totals.balances["bank"],502)
        XCTAssertEqual(totals.debt,480)
        try await verifyFrozenComparison(next,access)
        await next.lock()
        print("Accepted 213 records after lost receipt")
    }

    private func verifyFrozenComparison(_ next:FinanceService,_ access:ImportSendAccess) async throws {
        let directory=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:next.session,root:directory,master:master,book:seed.bookID)
        let backup=try await next.beginReviewedBackup(includingOriginals:false,access:access)
        let file=try await next.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:true)
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let frozen=try codec.readFrozen(file,material:backup.material)
        let stage=try await lab.prepareGraphs([file],material:backup.material,template:seed,includeFrozen:true)
        try await lab.confirm(stage.token)
        let matching=try await lab.compareDeliveries(source:next,access:access)
        XCTAssertTrue(matching.contains("原回执一致 3"))
        let marks=try XCTUnwrap(frozen.receipts)
        let first=try XCTUnwrap(marks.first { $0.cursor==211 })
        let second=try XCTUnwrap(marks.first { $0.cursor==212 })
        let wrong=FrozenEntityEvidence.Receipt(device:financeID(),record:second.record,cursor:212,verified:true)
        let mixed=try codec.sealFrozen(.init(history:frozen.history,packets:frozen.packets,receipts:[first,wrong]),material:backup.material)
        let preview=try await lab.prepareGraphs([mixed],material:backup.material,template:seed,includeFrozen:true)
        try await lab.confirm(preview.token)
        let report=try await lab.compareDeliveries(source:next,access:access)
        XCTAssertTrue(report.contains("原回执一致 1 · 无旧回执已找到 1 · 本次未见 0 · 不一致 1"))
        let back=try await lab.prepareRollback(material:backup.material)
        try await lab.confirm(back.token)
        let again=try await lab.compareDeliveries(source:next,access:access)
        XCTAssertEqual(again,matching)
        try await lab.close()
        do { _=try await lab.compareDeliveries(source:next,access:access);XCTFail() } catch FinanceError.stale {}
    }

    private func verifyJointReplica(_ lab:WritableBranches,_ view:EntityStream,_ replicas:[Data],_ key:String) async throws {
        let source=try await lab.current()
        let expense=try Posting(id:financeID(),business_date:"2024-04-09",entries:[Entry("food",3),Entry("bank",-3)])
        let command=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
            changes:[Revision(txID:expense.id,parent:nil,replacement:expense)])
        let preview=try await source.prepare(command)
        _=try await source.confirmFromNativeView(preview)
        let data=Data("connor-revote-proof-v1".utf8)
        let original=try await source.prepareOriginal(data)
        try await source.confirmOriginal(original.id)
        let ledger=try EntityLedger(view)
        let posting=try XCTUnwrap(ledger.ledger.transactions.first { $0.business_date=="2024-04-08" })
        let proof=try XCTUnwrap(EntityProof.change(view,posting.id,bytes:data).affected_ids.first)
        let link=try await lab.prepareLocalProof(posting.id,document:original.id)
        try await lab.confirmLocal(link.token)
        try await lab.verifyLocalProof(proof,document:original.id)
        let active=try await lab.current()
        let request=try await active.beginLocalBackup(includingOriginals:true)
        let package=try await active.confirmLocalBackup(id:request.id,reentered:request.material)
        let destination=root.appendingPathComponent(financeID())
        let fresh=try service(at:root.appendingPathComponent(financeID()))
        let localKey=SymmetricKey(size:.bits256)
        func open() throws -> WritableBranches {
            try WritableBranches(session:fresh.session,root:destination,master:localKey,book:seed.bookID)
        }
        let box=try open()
        let unresolved=try await box.prepareGraphs(replicas,material:key,template:seed)
        try await box.confirm(unresolved.token)
        var bad=package
        bad[bad.count-1]^=1
        do { _=try await box.prepare(bad,material:request.material);XCTFail() } catch {}
        do { _=try await box.prepare(package,material:key);XCTFail() } catch {}
        let restore=try await box.prepare(package,material:request.material)
        let hidden=try await box.current().originalIDs()
        XCTAssertTrue(hidden.isEmpty)
        try await box.confirm(restore.token)
        try await box.close()
        let reopened=try open()
        let branch=try await reopened.current()
        let ordinary=try await branch.snapshot()
        XCTAssertEqual(ordinary.ledger.transactions.map { $0.id },[expense.id])
        let bytes=try await branch.readOriginal(original.id)
        XCTAssertEqual(bytes,data)
        try await reopened.verifyLocalProof(proof,document:original.id)
        let write=try await reopened.prepareLocal(EntityEntry(kind:.expense,date:"2024-04-10",funding:"bank",other:"food",minor:"1"))
        try await reopened.confirmLocal(write.token)
        let back=try await reopened.prepareRollback(material:key)
        try await reopened.confirm(back.token)
        let prior=try await reopened.current().originalIDs()
        XCTAssertTrue(prior.isEmpty)
        let again=try await reopened.prepareRollback(material:request.material)
        try await reopened.confirm(again.token)
        try await reopened.verifyLocalProof(proof,document:original.id)
        let graph=try await reopened.exportGraphs(material:key)
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let result=try codec.reconcileHistory([graph],material:key)
        XCTAssertEqual(result.rows.count,206)
        XCTAssertEqual(result.imports.count,4)
        XCTAssertEqual(result.cuts["2024-03"]?.first?.count,152)
        XCTAssertEqual(result.cuts["2024-04"]?.first?.count,204)
        let updated=try EntityLedger(result.audit(seed).projection(seed))
        XCTAssertEqual(updated.totals.knownAssets,69)
        try await reopened.close()
        await fresh.lock()
        print("Joint replica preserves original and independent ledger")
    }

    private func verifyMixedRollback(_ host:FinanceService,_ access:ImportSendAccess,_ picks:[String],replicas:[Data]=[]) async throws {
        let before=try await host.inspectEntities(access)
        XCTAssertEqual(before.conflicts.count,picks.count)
        let draft=try await host.beginReviewedBackup(includingOriginals:false,access:access)
        let graph=try await host.confirmSharedHistory(id:draft.id,reentered:draft.material,includeFrozen:false)
        let key=replicas.isEmpty ? draft.material:Data(repeating:32,count:32).base64EncodedString()
        let archives=replicas.isEmpty ? [graph]:replicas
        let directory=root.appendingPathComponent(financeID())
        let lab=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        for _ in 0..<2 {
            let stage=try await lab.prepareGraphs(archives,material:key,template:seed)
            try await lab.confirm(stage.token)
        }
        do {
            _=try await lab.prepareLocal(EntityEntry(kind:.expense,date:"2024-04-02",funding:"bank",other:"food",minor:"2"))
            XCTFail("Pending local conflict accepted a new expense")
        } catch {}
        let expense=try Posting(id:financeID(),business_date:"2024-04-02",entries:[Entry("food",2),Entry("bank",-2)])
        let command=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
            changes:[Revision(txID:expense.id,parent:nil,replacement:expense)])
        let detached=try await lab.current()
        do { _=try await detached.prepare(command); XCTFail() } catch FinanceError.stale {}
        for selected in picks {
            let id=try XCTUnwrap(before.conflicts.first { before.options[$0]?[selected] != nil })
            let expired=try await lab.decisionList()
            let displayed=try await lab.decisionList()
            do { _=try await lab.prepareLocalDecision([id:selected],displayed:expired);XCTFail() } catch FinanceError.stale {}
            let decision=try await lab.prepareLocalDecision([id:selected],displayed:displayed)
            try await lab.confirmLocal(decision.token)
        }
        do { _=try await detached.prepare(command); XCTFail() } catch FinanceError.locked {}
        let unlocked=try await lab.current()
        _=try await unlocked.prepare(command)
        await unlocked.cancel()
        let write=try await lab.prepareLocal(EntityEntry(kind:.expense,date:replicas.isEmpty ? "2024-04-02":"2024-04-08",funding:"bank",other:"food",minor:"2"))
        try await lab.confirmLocal(write.token)
        if !replicas.isEmpty {
            let month=try await lab.prepareLocalMonth("2024-04")
            try await lab.confirmLocal(month.token)
        }
        try await lab.close()
        let restored=try WritableBranches(session:host.session,root:directory,master:master,book:seed.bookID)
        let back=try await restored.prepareRollback(material:key)
        try await restored.confirm(back.token)
        let pending=try await restored.localSummary()
        for selected in picks { XCTAssertTrue(pending.contains(selected)) }
        let forward=try await restored.prepareRollback(material:key)
        try await restored.confirm(forward.token)
        let file=try await restored.exportGraphs(material:key)
        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
        let result=try codec.reconcileHistory([file],material:key)
        if !replicas.isEmpty {
            let merged=try codec.reconcileHistory(archives,material:key)
            XCTAssertEqual(merged.rows.count,200)
            XCTAssertEqual(merged.imports.count,4)
            XCTAssertEqual(merged.imports,result.imports)
            XCTAssertTrue(Set(merged.rows).isSubset(of:Set(result.rows)))
            XCTAssertEqual(result.rows.count,204)
            XCTAssertEqual(result.cuts["2024-03"]?.first?.count,152)
            XCTAssertEqual(result.cuts["2024-04"]?.first?.count,204)
        }
        let state=try result.audit(seed).projection(seed)
        let totals=try EntityLedger(state).totals
        XCTAssertEqual(totals.knownAssets,70)
        XCTAssertEqual(totals.balances["bank"],500)
        XCTAssertEqual(totals.debt,480)
        let reports=try await restored.localMonths("2024-03")
        XCTAssertEqual(reports.last?.totals.debt,490)
        if !replicas.isEmpty { try await verifyJointReplica(restored,state,replicas,key) }
        try await restored.close()
        let current=try await host.inspectEntities(access)
        XCTAssertEqual(current,before)
        let inbox=try await host.inboxSnapshot()
        XCTAssertTrue((inbox.pendingEntities?[seed.bookID] ?? []).isEmpty)
        print("Accepted independent rollback of disputed history",picks.count)
    }

    func testBusinessFeedWithManifestFirst() async throws {
        guard let folder=ProcessInfo.processInfo.environment["CONNOR_BUSINESS_PAGES"] else { return }
        let key=SymmetricKey(data:Data(repeating:30,count:32))
        func file(_ name:String) throws -> Data {
            try Data(contentsOf:URL(fileURLWithPath:folder).appendingPathComponent(name+".json"))
        }
        let names=try JSONDecoder().decode([String].self,from:file("writers"))
        XCTAssertEqual(Set(names).count,6)
        var rows=[FinanceInbox.Delivery]()
        for name in names {
            let peer=financeID()
            for item in try JSONDecoder().decode([FinanceRecord].self,from:file(name)) {
                rows.append(.init(cursor:String(rows.count+1),deviceId:peer,recordId:item.recordId,envelope:item.envelope))
            }
        }
        XCTAssertEqual(rows.count,156)
        func access(_ local:FinanceService)->ImportSendAccess {
            ImportSendAccess(session:local.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                             enabled:true,version:1,keys:["1":key])
        }
        func receive(_ local:FinanceService,_ from:Int,_ to:Int,_ high:Int) async throws {
            let page=FinanceInbox.Page(records:Array(rows[from..<to]),nextCursor:String(to),highWater:String(high),hasMore:to<high)
            try await local.receivePage(scope:local.session.scope,after:String(from),data:JSONEncoder().encode(page))
        }
        let start=try service()
        try await receive(start,0,26,154)
        do { _=try await start.inspectEntities(access(start));XCTFail() } catch FinanceError.denied {}
        try await receive(start,26,100,154)
        try await receive(start,100,154,154)
        let partial=try await start.inspectEntities(access(start))
        XCTAssertNil(partial.verifiedImports)
        XCTAssertTrue(partial.incompleteImports)
        do { _=try await start.prepareMonth("2024-03",access:access(start));XCTFail() } catch FinanceError.stale {}
        await start.lock()
        let next=try service()
        try await receive(next,154,155,155)
        let incomplete=try await next.inspectEntities(access(next))
        XCTAssertNil(incomplete.verifiedImports)
        XCTAssertTrue(incomplete.incompleteImports)
        do { _=try await next.prepareMonth("2024-03",access:access(next));XCTFail() } catch FinanceError.stale {}
        try await receive(next,155,156,156)
        try await receive(next,155,156,156)
        await next.lock()
        let end=try service()
        let view=try await end.inspectEntities(access(end))
        XCTAssertTrue(view.waiting.isEmpty && view.conflicts.isEmpty)
        XCTAssertEqual(try view.month("2024-03").operations.count,152)
        XCTAssertFalse(view.incompleteImports)
        _=try await end.prepareMonth("2024-03",access:access(end))
        XCTAssertEqual(try view.verifiedImports?.reviewedTotal(view),100)
        let ledger=try EntityLedger(view)
        XCTAssertEqual(ledger.totals.knownAssets,308)
        XCTAssertEqual(ledger.totals.debt,490)
        XCTAssertEqual(ledger.totals.balances["bank"],748)
        XCTAssertEqual(ledger.claims.values.first?.outstanding,30000)
        let scenarioEnv=ProcessInfo.processInfo.environment
        if scenarioEnv["CONNOR_SCENARIO_AUTHOR"] != nil || (scenarioEnv["CONNOR_SCENARIO_READ"] != nil && scenarioEnv["CONNOR_BUSINESS_EDITS"]==nil) {
            let author=scenarioEnv["CONNOR_SCENARIO_AUTHOR"] ?? "windows"
            var fields=["trip","trip-"+author,"CNY","500","confirmed","3",
                "1","00000000-0000-4000-8000-000000000001","income","100","open",
                "1","00000000-0000-4000-8000-000000000002","transfer","200","open",
                "2","00000000-0000-4000-8000-000000000003","expense","650","open",
                "2","00000000-0000-4000-8000-000000000004","repayment","50","settled",
                "3","00000000-0000-4000-8000-000000000005","allocation","90","open"]
            let auth=access(end)
            for (i,value) in [(0,"Trip"),(1," "),(2,"USD"),(3,"-0"),(4,""),(5,"121"),(6,"2"),(7,fields[12]),(8,"salary"),(9,"0"),(10,"paid"),(26,"4")] {
                var bad=fields
                bad[i]=value
                XCTAssertThrowsError(try EntityScenario.revise(view,bad))
            }
            if let output=scenarioEnv["CONNOR_SCENARIO_OUTPUT"] {
                let edit=try EntityScenario.revise(view,fields)
                let draft=try await end.prepareEntity(JSONEncoder().encode(edit),access:auth)
                let record=try await end.confirmEntity(draft.ticket,access:auth)
                let latest=try await end.inspectEntities(auth)
                let result=try XCTUnwrap(EntityLedger(latest).scenarios.values.first).project()
                XCTAssertEqual(result.balances,[600,-50,-50])
                XCTAssertEqual(result.firstShortfall,2)
                XCTAssertThrowsError(try EntityScenario.revise(latest,fields))
                try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
                print("scenario author "+author)
                return
            }
            let folder=try XCTUnwrap(scenarioEnv["CONNOR_SCENARIO_READ"])
            var selected=""
            for (i,name) in names.enumerated() {
                let url=URL(fileURLWithPath:folder).appendingPathComponent(name+".json")
                let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
                XCTAssertEqual(batch.count,1)
                let record=try XCTUnwrap(batch.first)
                if name=="windows" { selected=try EntityStream.parse(record.open(owner:"42",epoch:"1",key:key),book:seed.bookID).op_id }
                rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:record.recordId,envelope:record.envelope))
            }
            try await receive(end,156,162,162)
            let decision=try await end.prepareEntityChoice(selected,access:auth)
            XCTAssertEqual(decision.before.heads[decision.before.conflicts.first ?? ""]?.count,6)
            _=try await end.confirmEntity(decision.ticket,access:auth)
            let agreed=try await end.inspectEntities(auth)
            let initial=try XCTUnwrap(EntityLedger(agreed).scenarios.values.first).project()
            XCTAssertEqual(initial.balances,[600,-50,-50])
            fields[19]="550"
            let draft=try await end.prepareSharedScenario(fields,access:auth,displayed:agreed)
            _=try await end.confirmEntity(draft.ticket,access:auth)
            let result=try EntityLedger(await end.inspectEntities(auth))
            let revised=try XCTUnwrap(result.scenarios.values.first).project()
            XCTAssertEqual(revised.balances,[600,50,50])
            XCTAssertNil(revised.firstShortfall)
            XCTAssertEqual(result.totals.knownAssets,308)
            XCTAssertEqual(result.totals.balances["bank"],748)
            XCTAssertEqual(result.totals.debt,490)
            let backup=try await end.beginReviewedBackup(includingOriginals:false,access:auth)
            let secret=backup.material
            let bytes=try await end.confirmSharedHistory(id:backup.id,reentered:secret,includeFrozen:false)
            let directory=root.appendingPathComponent(financeID())
            let lab=try WritableBranches(session:end.session,root:directory,master:master,book:seed.bookID)
            for _ in 0..<2 {
                let review=try await lab.prepareGraphs([bytes],material:secret,template:seed)
                try await lab.confirm(review.token)
            }
            fields[19]="650"
            let next=try await lab.prepareLocalScenario(fields)
            XCTAssertTrue(next.detail.contains("550"))
            try await lab.confirmLocal(next.token)
            try await lab.close()
            let reopened=try WritableBranches(session:end.session,root:directory,master:master,book:seed.bookID)
            let after=try await reopened.localSummary()
            XCTAssertTrue(after.contains("600 / -50 / -50"))
            let back=try await reopened.prepareRollback(material:secret)
            try await reopened.confirm(back.token)
            let prior=try await reopened.localSummary()
            XCTAssertTrue(prior.contains("600 / 50 / 50"))
            try await reopened.close()
            print("scenario decision after six heads")
            return
        }
        let watchEnv=ProcessInfo.processInfo.environment
        if let author=watchEnv["CONNOR_WATCH_AUTHOR"],let output=watchEnv["CONNOR_WATCH_OUTPUT"] {
            var fields=["XNAS","DEMO","USD","on","note-"+author,"2024-03-02","1234",author]
            for (index,value) in [(0,"xnas"),(2,"GBP"),(3,"yes"),(4,String(repeating:"a",count:2001)),(5,"2024-02-30"),(6,"01"),(6,"1000000000000"),(7," ")] {
                var bad=fields
                bad[index]=value
                XCTAssertThrowsError(try EntityWatch.revise(view,bad))
            }
            let auth=access(end)
            let edit=try EntityWatch.revise(view,fields)
            let draft=try await end.prepareEntity(JSONEncoder().encode(edit),access:auth)
            let record=try await end.confirmEntity(draft.ticket,access:auth)
            let latest=try await end.inspectEntities(auth)
            XCTAssertEqual(try EntityLedger(latest).watches.values.first?.note,"note-"+author)
            XCTAssertThrowsError(try EntityWatch.revise(latest,fields))
            fields[2]="CNY"
            XCTAssertThrowsError(try EntityWatch.revise(latest,fields))
            try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:output),options:.withoutOverwriting)
            print("watch author "+author)
            return
        }
        if let folder=watchEnv["CONNOR_WATCH_READ"],watchEnv["CONNOR_BUSINESS_EDITS"]==nil {
            let auth=access(end)
            var selected=""
            for (i,name) in names.enumerated() {
                let url=URL(fileURLWithPath:folder).appendingPathComponent(name+".json")
                let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:url))
                XCTAssertEqual(batch.count,1)
                let record=try XCTUnwrap(batch.first)
                if name=="windows" { selected=try EntityStream.parse(record.open(owner:"42",epoch:"1",key:key),book:seed.bookID).op_id }
                rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:record.recordId,envelope:record.envelope))
            }
            try await receive(end,156,162,162)
            let decision=try await end.prepareEntityChoice(selected,access:auth)
            XCTAssertEqual(decision.before.heads[decision.before.conflicts.first ?? ""]?.count,6)
            _=try await end.confirmEntity(decision.ticket,access:auth)
            let agreed=try await end.inspectEntities(auth)
            let off=["XNAS","DEMO","USD","off","reviewed","2024-03-02","1234","windows"]
            let draft=try await end.prepareSharedWatch(off,access:auth,displayed:agreed)
            _=try await end.confirmEntity(draft.ticket,access:auth)
            let result=try EntityLedger(await end.inspectEntities(auth))
            let watch=try XCTUnwrap(result.watches.values.first)
            XCTAssertFalse(watch.watch)
            XCTAssertEqual(watch.note,"reviewed")
            XCTAssertEqual(watch.quotes.first?.price_minor,"1234")
            XCTAssertEqual(result.totals.knownAssets,308)
            XCTAssertEqual(result.totals.debt,490)
            XCTAssertEqual(result.totals.balances["bank"],748)
            let backup=try await end.beginReviewedBackup(includingOriginals:false,access:auth)
            let secret=backup.material
            let bytes=try await end.confirmSharedHistory(id:backup.id,reentered:secret,includeFrozen:false)
            let directory=root.appendingPathComponent(financeID())
            let lab=try WritableBranches(session:end.session,root:directory,master:master,book:seed.bookID)
            for _ in 0..<2 {
                let review=try await lab.prepareGraphs([bytes],material:secret,template:seed)
                try await lab.confirm(review.token)
            }
            var follow=off
            follow[3]="on"
            follow[4]="branch-note"
            let edit=try await lab.prepareLocalWatch(follow)
            XCTAssertTrue(edit.detail.contains("reviewed"))
            try await lab.confirmLocal(edit.token)
            try await lab.close()
            let reopened=try WritableBranches(session:end.session,root:directory,master:master,book:seed.bookID)
            let after=try await reopened.localSummary()
            XCTAssertTrue(after.contains("branch-note"))
            let back=try await reopened.prepareRollback(material:secret)
            try await reopened.confirm(back.token)
            let prior=try await reopened.localSummary()
            XCTAssertTrue(prior.contains("reviewed"))
            XCTAssertFalse(prior.contains("branch-note"))
            try await reopened.close()
            print("watch decision checked after six heads")
            return
        }
        let entry=EntityEntry(kind:.expense,date:"2024-03-02",funding:"bank",other:"food=30,fees=8",minor:"38")
        for value in ["food=38","food=30,food=8","food=30,fees=7","food=38,fees=0","bank=30,fees=8","food=30,fees=08"] {
            var bad=entry
            bad.other=value
            XCTAssertThrowsError(try bad.edit(view,journal:seed))
        }
        let splitGrant=access(end)
        let split=try await end.prepareSharedEntry(entry,access:splitGrant,displayed:view)
        try verifySplitSubscription(rows,key,entry)
        let result=try EntityLedger(split.after).totals
        XCTAssertEqual(result.knownAssets,270)
        XCTAssertEqual(result.balances["bank"],710)
        if let destination=ProcessInfo.processInfo.environment["CONNOR_SPLIT_OUTPUT"] {
            let grant=splitGrant
            let first=try await end.confirmEntity(split.ticket,access:grant)
            let id=try XCTUnwrap(split.after.values.keys.first(where:{ view.values[$0] == nil }))
            let adjust=EntityEntry(kind:.amend,other:"food=31,fees=9",minor:"40",original:id)
            let revised=try await end.prepareSharedEntry(adjust,access:grant,displayed:split.after)
            let second=try await end.confirmEntity(revised.ticket,access:grant)
            let posted=try await end.inspectEntities(grant)
            XCTAssertEqual(try EntityLedger(posted).totals.knownAssets,268)
            XCTAssertEqual(try EntityLedger(posted).totals.balances["bank"],708)
            let pending=try await end.inboxSnapshot()
            XCTAssertEqual(pending.pendingEntities?[seed.bookID]?.count,2)
            try JSONEncoder().encode([first,second]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
            print("Accepted native split export")
            return
        }
        await end.cancelEntity(split.ticket)
        if let directory=ProcessInfo.processInfo.environment["CONNOR_SPLIT_READ"] {
            let grant=access(end)
            var pairs=[[FinanceRecord]]()
            for name in names {
                let file=URL(fileURLWithPath:directory).appendingPathComponent(name+".json")
                let pair=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                XCTAssertEqual(pair.count,2)
                pairs.append(pair)
            }
            for index in [1,0] {
                for (i,pair) in pairs.enumerated() {
                    let packet=pair[index]
                    rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                }
            }
            try await receive(end,156,162,162)
            let deferred=try await end.inspectEntities(grant)
            XCTAssertEqual(deferred.waiting.count,6)
            try await receive(end,162,168,168)
            try await receive(end,162,168,168)
            let ready=try await end.inspectEntities(grant)
            XCTAssertTrue(ready.waiting.isEmpty && ready.conflicts.isEmpty)
            XCTAssertEqual(try ready.month("2024-03").operations.count,164)
            let totals=try EntityLedger(ready).totals
            XCTAssertEqual(totals.knownAssets,68)
            XCTAssertEqual(totals.balances["bank"],508)
            XCTAssertEqual(totals.debt,490)
            XCTAssertEqual(try ready.verifiedImports?.reviewedTotal(ready),100)
            print("Accepted six native split pairs")
            if let path=ProcessInfo.processInfo.environment["CONNOR_PAIRED_READ"] {
                var votes=[EntityStream.Edit]()
                for (i,name) in names.enumerated() {
                    let file=URL(fileURLWithPath:path).appendingPathComponent(name+".json")
                    let packets=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                    XCTAssertEqual(packets.count,1)
                    let packet=try XCTUnwrap(packets.first)
                    votes.append(try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:key),book:seed.bookID))
                    rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                }
                try await chainBallot(rows,names:names,votes:votes,key:key)
                let winner=votes[try XCTUnwrap(names.firstIndex(of:"windows"))]
                let index=try XCTUnwrap(names.firstIndex(of:"windows"))
                let original=try EntityStream.parse(pairs[index][1].open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                let existing=rows[168+index]
                var partialRows=Array(rows.prefix(168))
                partialRows.append(.init(cursor:"169",deviceId:existing.deviceId,recordId:existing.recordId,envelope:existing.envelope))
                try await verifySingleDivergence(partialRows,ready,winner,XCTUnwrap(original.affected_ids.first),key)
                let linux=try XCTUnwrap(names.firstIndex(of:"linux"))
                let third=try EntityStream.parse(pairs[linux][1].open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                let harmony=try XCTUnwrap(names.firstIndex(of:"harmony"))
                let fourth=try EntityStream.parse(pairs[harmony][1].open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                try await verifySingleDivergence(partialRows,ready,winner,XCTUnwrap(original.affected_ids.first),key,
                                                 third:XCTUnwrap(third.affected_ids.first),fourth:XCTUnwrap(fourth.affected_ids.first))
                let ids=winner.affected_ids
                let inputs=ids.map { EntityEntry(kind:.amend,other:"fees=8,food=32",minor:"40",original:$0) }
                let stale=try await end.prepareSharedCorrections(inputs,access:grant,displayed:ready)
                try await receive(end,168,174,174)
                try await receive(end,168,174,174)
                do { _=try await end.confirmEntity(stale.ticket,access:grant);XCTFail() } catch {}
                let disputed=try await end.inspectEntities(grant)
                XCTAssertEqual(disputed.conflicts,Set(ids))
                XCTAssertEqual(disputed.heads[ids[0]]?.count,6)
                let other=try XCTUnwrap(votes.first { $0.op_id != winner.op_id })
                XCTAssertThrowsError(try disputed.combine([ids[0]:winner.op_id],book:seed.bookID))
                XCTAssertThrowsError(try disputed.combine([ids[0]:winner.op_id,ids[1]:other.op_id],book:seed.bookID))
                let selected=Dictionary(uniqueKeysWithValues:ids.map { ($0,winner.op_id) })
                let environment=ProcessInfo.processInfo.environment
                if let path=environment["CONNOR_PAIR_VOTE_READ"] {
                    let second=SymmetricKey(data:Data(repeating:31,count:32))
                    let rotated=ImportSendAccess(session:end.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                        enabled:true,version:2,keys:["1":key,"2":second])
                    var decisions=[String:EntityStream.Edit]()
                    for i in names.indices.reversed() {
                        let file=URL(fileURLWithPath:path).appendingPathComponent(names[i]+".json")
                        let packets=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                        XCTAssertEqual(packets.count,1)
                        let packet=try XCTUnwrap(packets.first)
                        decisions[names[i]]=try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:second),book:seed.bookID)
                        rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                    }
                    let held=try await end.prepareCombined(selected,displayed:disputed,access:rotated)
                    try await receive(end,174,179,179)
                    do { _=try await end.confirmEntity(held.ticket,access:rotated);XCTFail() } catch {}
                    let five=try await end.inspectEntities(rotated)
                    let op=try XCTUnwrap(decisions[names.last!]?.op_id)
                    let partial=try await end.prepareCombined(selected.mapValues { _ in op },displayed:five,access:rotated)
                    try await receive(end,179,180,180)
                    try await receive(end,179,180,180)
                    do { _=try await end.confirmEntity(partial.ticket,access:rotated);XCTFail() } catch {}
                    let waiting=try await end.inspectEntities(rotated)
                    XCTAssertEqual(waiting.conflicts,Set(ids))
                    XCTAssertEqual(waiting.heads[ids[0]]?.count,6)
                    let finalOp=try XCTUnwrap(decisions["windows"]?.op_id)
                    let final=try await end.prepareCombined(selected.mapValues { _ in finalOp },displayed:waiting,access:rotated)
                    _=try await end.confirmEntity(final.ticket,access:rotated)
                    let result=try await end.inspectEntities(rotated)
                    XCTAssertTrue(result.conflicts.isEmpty)
                    for row in winner.body.changes { XCTAssertEqual(result.values[row[0]]?.value,row[3]) }
                    XCTAssertEqual(try result.month("2024-03").operations.count,177)
                    let after=try EntityLedger(result).totals
                    XCTAssertEqual(after.knownAssets,68)
                    XCTAssertEqual(after.balances["bank"],508)
                    XCTAssertEqual(after.debt,490)
                    XCTAssertEqual(try result.verifiedImports?.reviewedTotal(result),100)
                    print("Paired six-way rotated decisions passed")
                    return
                }
                if let destination=environment["CONNOR_PAIR_VOTE_OUTPUT"] {
                    let author=try XCTUnwrap(environment["CONNOR_PAIR_VOTE_AUTHOR"])
                    let own=votes[try XCTUnwrap(names.firstIndex(of:author))]
                    let rotated=ImportSendAccess(session:end.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                        enabled:true,version:2,keys:["1":key,"2":SymmetricKey(data:Data(repeating:31,count:32))])
                    let same=Dictionary(uniqueKeysWithValues:ids.map { ($0,own.op_id) })
                    let current=try await end.inspectEntities(rotated)
                    let review=try await end.prepareCombined(same,displayed:current,access:rotated)
                    let record=try await end.confirmEntity(review.ticket,access:rotated)
                    let updated=try await end.inspectEntities(rotated)
                    XCTAssertTrue(updated.conflicts.isEmpty)
                    for row in own.body.changes { XCTAssertEqual(updated.values[row[0]]?.value,row[3]) }
                    try JSONEncoder().encode([record]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
                    print("Paired six-way vote saved")
                    return
                }
                let backup=try await end.beginReviewedBackup(includingOriginals:false,access:grant)
                let bytes=try await end.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:false)
                let folder=root.appendingPathComponent(financeID())
                let lab=try WritableBranches(session:end.session,root:folder,master:master,book:seed.bookID)
                let mounted=try await lab.prepareGraphs([bytes],material:backup.material,template:seed)
                try await lab.confirm(mounted.token)
                let list=try await lab.decisionList()
                let picked=try await lab.prepareLocalDecision(selected,displayed:list)
                try await lab.confirmLocal(picked.token)
                let beforePair=try await lab.decisionList()
                let changes=ids.enumerated().map { index,id in
                    EntityEntry(kind:.amend,other:index==0 ? "fees=9,food=34":"fees=9,food=28",minor:index==0 ? "43":"37",original:id)
                }
                do { _=try await lab.prepareLocalCorrections(changes,displayed:list);XCTFail() } catch FinanceError.stale {}
                let next=try await lab.prepareLocalCorrections(changes,displayed:beforePair)
                for id in ids { XCTAssertTrue(next.detail.contains(id)) }
                try await lab.confirmLocal(next.token)
                try await lab.close()
                let restored=try WritableBranches(session:end.session,root:folder,master:master,book:seed.bookID)
                let retained=try await restored.decisionList()
                let left=try XCTUnwrap(retained.view.values[ids[0]])
                let right=try XCTUnwrap(retained.view.values[ids[1]])
                XCTAssertEqual(left.operation,right.operation)
                XCTAssertTrue(left.value.contains("-43") && right.value.contains("-37"))
                XCTAssertEqual(try EntityLedger(retained.view).totals.knownAssets,68)
                try await restored.close()
                let untouched=try await end.inspectEntities(grant)
                XCTAssertEqual(untouched.conflicts,Set(ids))
                let review=try await end.prepareCombined(selected,displayed:disputed,access:grant)
                _=try await end.confirmEntity(review.ticket,access:grant)
                let final=try await end.inspectEntities(grant)
                XCTAssertTrue(final.conflicts.isEmpty && final.waiting.isEmpty)
                XCTAssertEqual(try final.month("2024-03").operations.count,171)
                let after=try EntityLedger(final).totals
                XCTAssertEqual(after.knownAssets,68)
                XCTAssertEqual(after.balances["bank"],508)
                XCTAssertEqual(after.debt,490)
                XCTAssertEqual(try final.verifiedImports?.reviewedTotal(final),100)
                print("Paired six-way resolution passed")
                return
            }
            if let destination=ProcessInfo.processInfo.environment["CONNOR_PAIRED_OUTPUT"] {
                let author=try XCTUnwrap(ProcessInfo.processInfo.environment["CONNOR_PAIRED_AUTHOR"])
                let step=author=="mac" ? 5 : 6
                var values=[EntityEntry]()
                for name in ["windows","android"] {
                    let index=try XCTUnwrap(names.firstIndex(of:name))
                    let op=try EntityStream.parse(pairs[index][1].open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                    let n=name=="windows" ? 40+step:40-step
                    values.append(EntityEntry(kind:.amend,other:"fees=9,food="+String(n-9),minor:String(n),original:op.affected_ids[0]))
                }
                let first=try await end.prepareSharedCorrections(values,access:grant,displayed:ready)
                await end.cancelEntity(first.ticket)
                do { _=try await end.confirmEntity(first.ticket,access:grant);XCTFail() } catch {}
                XCTAssertThrowsError(try EntityEntry.amendTogether([values[0],values[0]],in:ready,journal:seed))
                let batch=try await end.prepareSharedCorrections(values,access:grant,displayed:ready)
                XCTAssertEqual(try EntityLedger(batch.after).totals.knownAssets,68)
                let packet=try await end.confirmEntity(batch.ticket,access:grant)
                let check=try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                XCTAssertEqual(check.parents.count,2)
                XCTAssertEqual(check.body.changes.count,2)
                let saved=try await end.inboxSnapshot()
                XCTAssertEqual(saved.pendingEntities?[seed.bookID]?.count,1)
                try JSONEncoder().encode([packet]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
                print("Paired draft saved")
                return
            }
            if let edits=ProcessInfo.processInfo.environment["CONNOR_BUSINESS_EDITS"] {
                var selected=""
                var wave=[FinanceInbox.Delivery]()
                for (i,name) in names.enumerated() {
                    let file=URL(fileURLWithPath:edits).appendingPathComponent(name+".json")
                    let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                    let packet=try XCTUnwrap(batch.first)
                    if name=="windows" {
                        selected=try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:key),book:seed.bookID).op_id
                    }
                    wave.append(.init(cursor:String(157+i),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                }
                rows=Array(rows.prefix(156))+wave
                for index in [1,0] {
                    for (i,pair) in pairs.enumerated() {
                        let packet=pair[index]
                        rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                    }
                }
                if let path=scenarioEnv["CONNOR_REVOTE_OUTPUT"] ?? scenarioEnv["CONNOR_REPLICA_OUTPUT"] {
                    let author=try XCTUnwrap(scenarioEnv["CONNOR_REVOTE_AUTHOR"] ?? scenarioEnv["CONNOR_REPLICA_AUTHOR"])
                    let index=try XCTUnwrap(names.firstIndex(of:author))
                    for root in ["CONNOR_WATCH_READ","CONNOR_SCENARIO_READ","CONNOR_MANIFEST_READ"] {
                        let base=try XCTUnwrap(scenarioEnv[root])
                        for (i,name) in names.enumerated() {
                            let file=URL(fileURLWithPath:base).appendingPathComponent(name+".json")
                            let data=try Data(contentsOf:file)
                            let packet:FinanceRecord
                            if root=="CONNOR_MANIFEST_READ" { packet=try JSONDecoder().decode(FinanceRecord.self,from:data) }
                            else { packet=try XCTUnwrap(JSONDecoder().decode([FinanceRecord].self,from:data).first) }
                            rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                        }
                    }
                    let host=try service(at:root.appendingPathComponent(financeID()))
                    try await receive(host,0,100,156)
                    try await receive(host,100,156,156)
                    let grant=access(host)
                    let old=try await host.prepareMonth("2024-03",access:grant)
                    try await host.confirmMonth(old.ticket,access:grant)
                    try await receive(host,156,192,192)
                    let second=SymmetricKey(data:Data(repeating:31,count:32))
                    let rotated=ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                        enabled:true,version:2,keys:["1":key,"2":second])
                    if scenarioEnv["CONNOR_REPLICA_OUTPUT"] != nil {
                        let base=try XCTUnwrap(scenarioEnv["CONNOR_REVOTE_READ"])
                        let file=URL(fileURLWithPath:base).appendingPathComponent(author+".json")
                        let votes=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                        for packet in votes {
                            rows.append(.init(cursor:String(rows.count+1),deviceId:rows[index*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                        }
                        try await receive(host,192,195,195)
                        let draft=try await host.beginReviewedBackup(includingOriginals:false,access:rotated)
                        let encrypted=try await host.confirmSharedHistory(id:draft.id,reentered:draft.material,includeFrozen:false)
                        let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
                        let graph=try codec.reconcileHistory([encrypted],material:draft.material)
                        XCTAssertEqual(graph.rows.count,185)
                        XCTAssertEqual(graph.imports.count,4)
                        XCTAssertEqual(graph.cuts["2024-03"]?.first?.count,152)
                        let material=Data(repeating:32,count:32).base64EncodedString()
                        try codec.seal(graph,material:material).write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
                        print("replica author",author)
                        return
                    }
                    var outgoing=[FinanceRecord]()
                    for offset in [156,174,180] {
                        let row=rows[offset+index]
                        let packet=FinanceRecord(recordId:row.recordId,envelope:row.envelope)
                        let winner=try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:key),book:seed.bookID)
                        let review=try await host.prepareEntityChoice(winner.op_id,access:rotated)
                        let vote=try await host.confirmEntity(review.ticket,access:rotated)
                        let edit=try EntityStream.parse(vote.open(owner:"42",epoch:"1",key:second),book:seed.bookID)
                        XCTAssertEqual(edit.parents.count,6)
                        XCTAssertEqual(edit.body.changes.first?[3],winner.body.changes.first?[3])
                        outgoing.append(vote)
                    }
                    let result=try await host.inspectEntities(rotated)
                    XCTAssertTrue(result.conflicts.isEmpty)
                    XCTAssertEqual(try result.month("2024-03").operations.count,185)
                    try JSONEncoder().encode(outgoing).write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
                    print("revote author",author)
                    return
                }
                for missing in [true,false] {
                    let host=try service(at:root.appendingPathComponent(financeID()))
                    let auth=access(host)
                    try await receive(host,0,100,156)
                    try await receive(host,100,156,156)
                    let old=try await host.prepareMonth("2024-03",access:auth)
                    try await host.confirmMonth(old.ticket,access:auth)
                    let clean=try await host.inspectEntities(auth)
                    let ordinary=try EntityEntry(kind:.expense,date:"2024-04-02",funding:"bank",other:"food",minor:"2").edit(clean,journal:seed)
                    try await receive(host,156,162,162)
                    do { _=try await host.prepareEntity(JSONEncoder().encode(ordinary),access:auth); XCTFail() } catch FinanceError.stale {}
                    let pending=try await host.inspectEntities(auth)
                    let disputed=try XCTUnwrap(pending.conflicts.first)
                    let valid=try pending.combine([disputed:selected],book:seed.bookID)
                    var forged=valid.body.changes
                    forged[0][3]="[\"void\"]"
                    let badPick=EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:seed.bookID,
                        op_id:financeID(),command_id:financeID(),kind:"entity.resolve",affected_ids:valid.affected_ids,
                        parents:valid.parents,dependencies:[],body:.init(changes:forged))
                    do { _=try await host.prepareEntity(JSONEncoder().encode(badPick),access:auth); XCTFail() }
                    catch FinanceError.stale {}
                    let stale=try await host.prepareEntityChoice(selected,access:auth)
                    try await receive(host,162,168,168)
                    let partial=try await host.inspectEntities(auth)
                    XCTAssertEqual(partial.waiting.count,6)
                    if !missing { try await receive(host,168,174,174) }
                    do { _=try await host.confirmEntity(stale.ticket,access:auth); XCTFail() } catch FinanceError.stale {}
                    if missing {
                        do { _=try await host.prepareEntityChoice(selected,access:auth); XCTFail() } catch {}
                        try await receive(host,168,174,174)
                    }
                    if !missing {
                        try await verifyMixedRollback(host,auth,[selected])
                    }
                    let choice=try await host.prepareEntityChoice(selected,access:auth)
                    let vote=try await host.confirmEntity(choice.ticket,access:auth)
                    let body=try vote.open(owner:"42",epoch:"1",key:key)
                    XCTAssertEqual(try EntityStream.parse(body,book:seed.bookID).parents.count,6)
                    let result=try await host.inspectEntities(auth)
                    XCTAssertEqual(try result.month("2024-03").operations.count,171)
                    let t=try EntityLedger(result).totals
                    XCTAssertEqual(t.knownAssets,72)
                    XCTAssertEqual(t.balances["bank"],502)
                    XCTAssertEqual(t.debt,480)
                    XCTAssertEqual(try result.verifiedImports?.reviewedTotal(result),100)
                    let history=try await host.monthHistory("2024-03",access:auth)
                    XCTAssertEqual(history.last?.totals.debt,490)
                    if let path=ProcessInfo.processInfo.environment["CONNOR_MANIFEST_READ"] {
                        let second=SymmetricKey(data:Data(repeating:31,count:32))
                        let rotated=ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                            enabled:true,version:2,keys:["1":key,"2":second])
                        rows=Array(rows.prefix(174))
                        for (i,name) in names.enumerated() {
                            let url=URL(fileURLWithPath:path).appendingPathComponent(name+".json")
                            let p=try JSONDecoder().decode(FinanceRecord.self,from:Data(contentsOf:url))
                            rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:p.recordId,envelope:p.envelope))
                        }
                        try await receive(host,174,180,180)
                        do { _=try await host.inspectEntities(auth); XCTFail() } catch FinanceError.denied {}
                        let replay=try await host.inspectEntities(rotated)
                        XCTAssertEqual(replay.originalOffers.count,1)
                        XCTAssertEqual(try replay.month("2024-03").operations.count,171)
                        XCTAssertEqual(try EntityLedger(replay).totals.knownAssets,72)
                        let offered=try XCTUnwrap(replay.originalOffers.values.first)
                        let preview=try await host.prepareNotice(offered,displayed:replay,access:rotated)
                        XCTAssertEqual(preview.missing,[0,1])
                        await host.cancel()
                        let ids=try await host.originalIDs()
                        XCTAssertTrue(ids.isEmpty)
                        let expired=try await host.prepareNotice(offered,displayed:replay,access:rotated)
                        let clear=try offered.open(owner:"42",epoch:"1",key:second)
                        var fields=try XCTUnwrap(JSONSerialization.jsonObject(with:clear) as? [Any])
                        if missing { fields[3]=financeID() } else { fields[8]=Data(repeating:4,count:32).base64EncodedString() }
                        let bad=try FinanceRecord.seal(JSONSerialization.data(withJSONObject:fields,options:.withoutEscapingSlashes),owner:"42",epoch:"1",version:"2",key:second)
                        rows.append(.init(cursor:"181",deviceId:rows[0].deviceId,recordId:bad.recordId,envelope:bad.envelope))
                        try await receive(host,180,181,181)
                        let client=SyntheticFinancePull(scope:host.session.scope,signer:signer) { _ in
                            XCTFail("Expired notice issued a request")
                            throw FinanceError.denied
                        }
                        do { try await host.confirmPartTransfer(expired.ticket,transport:client); XCTFail() } catch FinanceError.stale {}
                        do { _=try await host.inspectEntities(rotated); XCTFail() } catch {}
                        rows=Array(rows.prefix(174))
                        print("Accepted 180 records with six matching sealed notices")
                    }
                    await host.lock()
                }
                print("Accepted 174 records with independent changes after six-way review")
                if let watch=scenarioEnv["CONNOR_WATCH_READ"],let scenario=scenarioEnv["CONNOR_SCENARIO_READ"],
                   let notices=scenarioEnv["CONNOR_MANIFEST_READ"] {
                    var votes=[selected]
                    for folder in [watch,scenario,notices] {
                        for (i,name) in names.enumerated() {
                            let file=URL(fileURLWithPath:folder).appendingPathComponent(name+".json")
                            let data=try Data(contentsOf:file)
                            let p:FinanceRecord
                            if folder==notices { p=try JSONDecoder().decode(FinanceRecord.self,from:data) }
                            else {
                                p=try XCTUnwrap(JSONDecoder().decode([FinanceRecord].self,from:data).first)
                                if name=="windows" { votes.append(try EntityStream.parse(p.open(owner:"42",epoch:"1",key:key),book:seed.bookID).op_id) }
                            }
                            rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:p.recordId,envelope:p.envelope))
                        }
                    }
                    XCTAssertEqual(rows.count,192)
                    let second=SymmetricKey(data:Data(repeating:31,count:32))
                    let revote=scenarioEnv["CONNOR_REVOTE_READ"]
                    var activeVotes=votes
                    if let revote {
                        activeVotes=[]
                        for index in [2,1,0] {
                            for (i,name) in names.enumerated() {
                                let file=URL(fileURLWithPath:revote).appendingPathComponent(name+".json")
                                let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                                guard batch.count==3 else { throw FinanceError.invalid }
                                let packet=batch[index]
                                if name=="windows" {
                                    let result=try EntityStream.parse(packet.open(owner:"42",epoch:"1",key:second),book:seed.bookID)
                                    activeVotes.append(result.op_id)
                                }
                                rows.append(.init(cursor:String(rows.count+1),deviceId:rows[i*26].deviceId,recordId:packet.recordId,envelope:packet.envelope))
                            }
                        }
                        XCTAssertEqual(rows.count,210)
                        if let dir=scenarioEnv["CONNOR_DELIVERY_READ"] {
                            for name in names {
                                let path=URL(fileURLWithPath:dir).appendingPathComponent(name+".bin")
                                try await verifyHistoricalDelivery(Data(contentsOf:path),second)
                            }
                        }
                    }
                    for order in [activeVotes,Array(activeVotes.reversed())] {
                        let location=root.appendingPathComponent(financeID())
                        let host=try service(at:location)
                        let auth=access(host)
                        try await receive(host,0,100,156)
                        try await receive(host,100,156,156)
                        let old=try await host.prepareMonth("2024-03",access:auth)
                        try await host.confirmMonth(old.ticket,access:auth)
                        try await receive(host,156,186,192)
                        try await receive(host,186,192,192)
                        let rotated=ImportSendAccess(session:host.session,book:seed.bookID,signingKey:signer.publicKey.rawRepresentation,
                            enabled:true,version:2,keys:["1":key,"2":second])
                        if revote != nil {
                            let oldTicket=try await host.prepareEntityChoice(selected,access:rotated)
                            for start in [192,198,204] { try await receive(host,start,start+6,210) }
                            do { _=try await host.confirmEntity(oldTicket.ticket,access:rotated); XCTFail() } catch FinanceError.stale {}
                            let disputed=try await host.inspectEntities(rotated)
                            XCTAssertEqual(disputed.history.count,200)
                            XCTAssertEqual(disputed.conflicts.count,3)
                            for id in disputed.conflicts {
                                XCTAssertEqual(disputed.heads[id]?.count,6)
                                XCTAssertTrue(Set(disputed.heads[id] ?? []).isDisjoint(with:votes))
                            }
                        }
                        var replicas=[Data]()
                        if let root=scenarioEnv["CONNOR_REPLICA_READ"] {
                            let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
                            let material=Data(repeating:32,count:32).base64EncodedString()
                            for name in names {
                                let raw=try Data(contentsOf:URL(fileURLWithPath:root).appendingPathComponent(name+".bin"))
                                let graph=try codec.reconcileHistory([raw],material:material)
                                XCTAssertEqual(graph.rows.count,185)
                                XCTAssertEqual(graph.imports.count,4)
                                XCTAssertEqual(graph.cuts["2024-03"]?.first?.count,152)
                                let ledger=try EntityLedger(graph.audit(seed).projection(seed))
                                XCTAssertEqual(ledger.watches.values.first?.note,"note-"+name)
                                XCTAssertEqual(ledger.scenarios.values.first?.name,"trip-"+name)
                                replicas.append(raw)
                            }
                            if order != activeVotes { replicas.reverse() }
                        }
                        try await verifyMixedRollback(host,rotated,order,replicas:replicas)
                        var newVotes=[FinanceRecord]()
                        for (i,candidate) in order.enumerated() {
                            do { _=try await host.reviewEntityDelivery(limit:3,access:rotated); XCTFail() } catch FinanceError.stale {}
                            let draft=try await host.prepareEntityChoice(candidate,access:rotated)
                            let vote=try await host.confirmEntity(draft.ticket,access:rotated)
                            newVotes.append(vote)
                            let body=try vote.open(owner:"42",epoch:"1",key:second)
                            XCTAssertEqual(try EntityStream.parse(body,book:seed.bookID).parents.count,6)
                            let step=try await host.inspectEntities(rotated)
                            XCTAssertEqual(step.conflicts.count,2-i)
                            XCTAssertEqual(step.originalOffers.count,1)
                        }
                        let result=try await host.inspectEntities(rotated)
                        XCTAssertEqual(try result.month("2024-03").operations.count,revote==nil ? 185:203)
                        let ledger=try EntityLedger(result)
                        XCTAssertEqual(ledger.totals.knownAssets,72)
                        XCTAssertEqual(ledger.totals.balances["bank"],502)
                        XCTAssertEqual(ledger.totals.debt,480)
                        XCTAssertEqual(try result.verifiedImports?.reviewedTotal(result),100)
                        XCTAssertEqual(ledger.watches.values.first?.note,"note-windows")
                        XCTAssertEqual(ledger.scenarios.values.first?.name,"trip-windows")
                        XCTAssertEqual(try ledger.scenarios.values.first?.project().balances,[600,-50,-50])
                        if revote != nil,order==activeVotes {
                            if let path=scenarioEnv["CONNOR_DELIVERY_OUTPUT"] {
                                let april=try await host.prepareMonth("2024-04",access:rotated)
                                try await host.confirmMonth(april.ticket,access:rotated)
                                let backup=try await host.beginReviewedBackup(includingOriginals:false,access:rotated)
                                let file=try await host.confirmSharedHistory(id:backup.id,reentered:backup.material,includeFrozen:true)
                                let codec=EntityArchive(owner:"42",epoch:"1",book:seed.bookID)
                                let snapshot=try codec.readFrozen(file,material:backup.material)
                                XCTAssertEqual(snapshot.history.rows.count,203)
                                XCTAssertEqual(snapshot.history.cuts["2024-04"]?.first?.count,203)
                                XCTAssertEqual(snapshot.history.cuts["2024-03"]?.first?.count,152)
                                XCTAssertEqual(snapshot.history.imports.count,4)
                                XCTAssertEqual(snapshot.packets.sorted { $0.recordId<$1.recordId },newVotes.sorted { $0.recordId<$1.recordId })
                                let device="00000000-0000-4000-8000-000000000099"
                                // This stream visited scenario, watch, repayment in reverse business order.
                                let marks=[FrozenEntityEvidence.Receipt(device:device,record:newVotes[2].recordId,cursor:211,verified:true),
                                           FrozenEntityEvidence.Receipt(device:device,record:newVotes[1].recordId,cursor:212,verified:false)]
                                let material=Data(repeating:33,count:32).base64EncodedString()
                                let bytes=try codec.sealFrozen(.init(history:snapshot.history,packets:snapshot.packets,receipts:marks),material:material)
                                XCTAssertEqual(try codec.readFrozen(bytes,material:material).receipts?.count,2)
                                try bytes.write(to:URL(fileURLWithPath:path),options:.withoutOverwriting)
                                print("Delivery snapshot sealed")
                            }
                            try await verifyThreeDeliveries(host,rotated,location,rows,newVotes,key,second)
                        } else { await host.lock() }
                    }
                    print("Accepted",rows.count,"records and three independent decisions both ways")
                }
            }
            return
        }
        print("Accepted 156 business records with delayed import parts")
        let env=ProcessInfo.processInfo.environment
        guard let writer=env["CONNOR_BUSINESS_WRITER"],
              env["CONNOR_BUSINESS_EDITS"] != nil || env["CONNOR_BUSINESS_EDIT_OUTPUT"] != nil else { return }
        let grant=access(end)
        let month=try await end.prepareMonth("2024-03",access:grant)
        try await end.confirmMonth(month.ticket,access:grant)
        let principal=writer=="mac" ? 360 : 370
        let parts=["2024-03","2024-03-01","bank","loan",String(principal),"interest","15","fees","1"]
        let first=FinanceRecord(recordId:rows[0].recordId,envelope:rows[0].envelope)
        let header=try ImportBatchEvent(first.open(owner:"42",epoch:"1",key:key)).header
        let inputs=try rows.map { row in
            let record=FinanceRecord(recordId:row.recordId,envelope:row.envelope)
            return FrozenEntityEvidence.Audit.Input(record:row.recordId,body:try record.open(owner:"42",epoch:"1",key:key))
        }
        let baseline=FrozenEntityEvidence.Audit(inputs:inputs,reviewed:100)
        _=try baseline.projection(seed)
        for (field,value) in [("command_id",header.command),("op_id",header.operation)] {
            let normal=try EntityEntry.repayment(view,parts,correcting:true)
            var object=try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(normal)) as? [String:Any])
            object[field]=value
            let body=try JSONSerialization.data(withJSONObject:object)
            do { _=try await end.prepareEntity(body,access:grant); XCTFail() } catch FinanceError.duplicate {}
            var local=baseline
            local.localChanges=[body]
            let combined=FrozenEntityEvidence.Audit(inputs:inputs+[.init(record:financeID(),body:body)],reviewed:100)
            for archive in [local,combined] {
                do { _=try archive.projection(seed); XCTFail() } catch FinanceError.duplicate {}
            }
        }
        let unchanged=try await end.inboxSnapshot()
        XCTAssertTrue((unchanged.pendingEntities?[seed.bookID] ?? []).isEmpty)
        let change=try await end.prepareSharedRepayment(parts,correcting:true,access:grant,displayed:view)
        let own=try await end.confirmEntity(change.ticket,access:grant)
        let changed=try EntityLedger(change.after)
        XCTAssertEqual(changed.totals.knownAssets,312)
        XCTAssertEqual(changed.totals.debt,Int64(800-principal))
        let stored=try await end.inboxSnapshot()
        XCTAssertEqual(stored.pendingEntities?[seed.bookID]?.first,own)
        if let destination=env["CONNOR_BUSINESS_EDIT_OUTPUT"] {
            try JSONEncoder().encode([own]).write(to:URL(fileURLWithPath:destination),options:.withoutOverwriting)
        }
        if let directory=env["CONNOR_BUSINESS_EDITS"] {
            var selected=""
            for name in names where name != writer {
                let file=URL(fileURLWithPath:directory).appendingPathComponent(name+".json")
                let batch=try JSONDecoder().decode([FinanceRecord].self,from:Data(contentsOf:file))
                XCTAssertEqual(batch.count,1)
                let packet=try XCTUnwrap(batch.first)
                if name=="windows" {
                    let original=try packet.open(owner:"42",epoch:"1",key:key)
                    selected=try EntityStream.parse(original,book:seed.bookID).op_id
                }
                rows.append(.init(cursor:String(rows.count+1),deviceId:financeID(),recordId:packet.recordId,envelope:packet.envelope))
            }
            try await receive(end,156,160,160)
            let localEdit=try EntityStream.parse(own.open(owner:"42",epoch:"1",key:key),book:seed.bookID)
            let oldChoice=try await end.prepareEntityChoice(localEdit.op_id,access:grant)
            XCTAssertEqual(oldChoice.before.heads[localEdit.affected_ids[0]]?.count,5)
            try await receive(end,160,161,161)
            do { _=try await end.confirmEntity(oldChoice.ticket,access:grant);XCTFail() } catch FinanceError.stale {}
            let pending=try await end.inboxSnapshot()
            XCTAssertEqual(pending.pendingEntities?[seed.bookID]?.count,1)
            let fork=try await end.inspectEntities(grant)
            let id=try XCTUnwrap(fork.conflicts.first)
            XCTAssertEqual(fork.heads[id]?.count,6)
            XCTAssertThrowsError(try EntityLedger(fork))
            do { _ = try await end.reviewEntityDelivery(limit:1,access:grant); XCTFail() } catch FinanceError.stale {}
            let old=try await end.monthHistory("2024-03",access:grant)
            XCTAssertEqual(old.last?.totals.debt,490)
            let choice=try await end.prepareEntityChoice(selected,access:grant)
            let vote=try await end.confirmEntity(choice.ticket,access:grant)
            let decision=try EntityStream.parse(vote.open(owner:"42",epoch:"1",key:key),book:seed.bookID)
            XCTAssertEqual(decision.parents.count,6)
            _ = try await end.reviewEntityDelivery(limit:2,access:grant)
            await end.lock()
            let reopened=try service()
            let merged=try await reopened.inspectEntities(access(reopened))
            let final=try EntityLedger(merged)
            XCTAssertEqual(final.totals.balances["bank"],742)
            XCTAssertEqual(final.totals.debt,480)
            XCTAssertEqual(final.totals.knownAssets,312)
            XCTAssertEqual(final.claims.values.first?.outstanding,30000)
            XCTAssertEqual(try merged.verifiedImports?.reviewedTotal(merged),100)
            print("Accepted explicit six-parent March correction after restart")
        }
    }

    func testEntityRotationRequiresUnspentOfferAfterRestart() async throws {
        let local = try service(), access = grant(local), server = Server()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        let draft = try await local.prepareEntity(JSONEncoder().encode(sample.operations[0]), access: access)
        let old = try await local.confirmEntity(draft.ticket, access: access)
        await local.lock()
        let next = try service(), updated = grant(next, version: 2)
        let client = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let phase = try await next.sendEntity(access: updated, transport: client)
        XCTAssertEqual(phase, .sealed)
        let probes = await server.probes, offered = await server.offered
        XCTAssertEqual(probes, [old.recordId])
        XCTAssertTrue(offered.isEmpty)
        let sent = try await next.sendEntity(access: updated, transport: client)
        XCTAssertEqual(sent, .receipt)
        let records = await server.accepted
        let replacement = try XCTUnwrap(records.first)
        XCTAssertNotEqual(replacement.recordId, old.recordId)
        XCTAssertEqual(replacement.envelope.keyVersion, "2")
        XCTAssertEqual(try old.open(owner: "42", epoch: "1", key: keys["1"]!),
                       try replacement.open(owner: "42", epoch: "1", key: keys["2"]!))
    }

    func testAttemptWithoutReceiptCannotRotateAfterRestart() async throws {
        let local = try service(), access = grant(local), server = Server()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        let draft = try await local.prepareEntity(JSONEncoder().encode(sample.operations[0]), access: access)
        let old = try await local.confirmEntity(draft.ticket, access: access)
        let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        await server.interrupt()
        do { _ = try await local.sendEntity(access: access, transport: client); XCTFail() } catch is CancellationError {}
        await local.lock()
        let next = try service(), updated = grant(next, version: 2)
        let retry = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let phase = try await next.sendEntity(access: updated, transport: retry)
        XCTAssertEqual(phase, .attempted)
        let probes = await server.probes, offered = await server.offered
        XCTAssertEqual(probes, [old.recordId, old.recordId])
        XCTAssertEqual(offered, [old])
    }

    func testOneShotPrefixDoesNotOfferLaterEditsAndReconcilesLostReply() async throws {
        let host = try service(), access = grant(host), server = Server()
        let url = try XCTUnwrap(Bundle.module.url(forResource:"entity-stream-v1",withExtension:"json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self,from:Data(contentsOf:url))
        func append(_ number:Int) async throws -> FinanceRecord {
            let preview = try await host.prepareEntity(JSONEncoder().encode(sample.operations[number]),access:access)
            return try await host.confirmEntity(preview.ticket,access:access)
        }
        let first = try await append(0)
        let review = try await host.reviewEntityDelivery(limit:2,access:access)
        let second = try await append(1)
        let transport = SyntheticFinancePull(scope:host.session.scope,signer:signer) { try await server.transport($0) }
        XCTAssertEqual(review.records,[first.recordId])
        let count = try await host.deliverReviewed(review.ticket,access:access,transport:transport)
        XCTAssertEqual(count,1)
        do { _ = try await host.deliverReviewed(review.ticket,access:access,transport:transport); XCTFail() } catch {}
        let tail = try await host.reviewEntityDelivery(limit:1,access:access)
        await server.interruptAfterAccepting()
        do { _ = try await host.deliverReviewed(tail.ticket,access:access,transport:transport); XCTFail() } catch is CancellationError {}
        let retry = try await host.reviewEntityDelivery(limit:1,access:access)
        let settled = try await host.deliverReviewed(retry.ticket,access:access,transport:transport)
        XCTAssertEqual(settled,1)
        let offered = await server.offered
        XCTAssertEqual(offered,[first,second])
    }

    func testEntityEchoWithoutMatchingLookupDoesNotResubmit() async throws {
        let local=try service(), access=grant(local), server=Server()
        let draft=try await local.prepareSharedEntry(EntityEntry(kind:.setup),access:access)
        let packet=try await local.confirmEntity(draft.ticket,access:access)
        let client=SyntheticFinancePull(scope:local.session.scope,signer:signer) { try await server.transport($0) }
        let row=FinanceInbox.Delivery(cursor:"1",deviceId:device,recordId:packet.recordId,envelope:packet.envelope)
        let page=FinanceInbox.Page(records:[row],nextCursor:"1",highWater:"1",hasMore:false)
        try await local.receivePage(scope:local.session.scope,after:"0",data:JSONEncoder().encode(page))
        do { _=try await local.sendEntity(access:access,transport:client); XCTFail() } catch FinanceError.stale {}
        let other=FinanceRecord(recordId:financeID(),envelope:packet.envelope)
        await server.replaceHistory([other,packet])
        do { _=try await local.sendEntity(access:access,transport:client); XCTFail() } catch FinanceError.corrupt {}
        let box=try await local.inboxSnapshot()
        XCTAssertEqual(box.pendingEntities?[seed.bookID],[packet])
        await server.replaceHistory([packet])
        let result=try await local.sendEntity(access:access,transport:client)
        XCTAssertEqual(result,.verified)
        let offered=await server.offered
        XCTAssertTrue(offered.isEmpty)
    }

    func testEntityLostReceiptAndAuthenticatedEcho() async throws {
        let local = try service(), access = grant(local), server = Server()
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        let draft = try await local.prepareEntity(JSONEncoder().encode(sample.operations[0]), access: access)
        let record = try await local.confirmEntity(draft.ticket, access: access)
        let initial = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        await server.interruptAfterAccepting()
        do { _ = try await local.sendEntity(access: access, transport: initial); XCTFail() } catch is CancellationError {}
        await local.lock()
        let next = try service(), updated = grant(next, version: 2)
        let client = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let status = try await next.sendEntity(access: updated, transport: client)
        XCTAssertEqual(status, .receipt)
        let pending = try await next.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(pending.preview.frozenAwaiting, 1)
        let signed=try await next.beginReviewedBackup(includingOriginals:false,access:updated)
        let first=try await next.confirmSharedHistory(id:signed.id,reentered:signed.material,includeFrozen:true)
        let codec=EntityArchive(owner:next.session.scope.owner,epoch:next.session.scope.epoch,book:seed.bookID)
        let received=try codec.readFrozen(first,material:signed.material)
        XCTAssertEqual(received.packets,[record])
        XCTAssertEqual(received.receipts?.first?.verified,false)
        do {
            _=try await next.confirmSharedHistory(id:signed.id,reentered:signed.material,includeFrozen:true)
            XCTFail("reused confirmation")
        } catch FinanceError.stale {}
        let stale=try await next.beginReviewedBackup(includingOriginals:false,access:updated)
        let delivery = FinanceInbox.Delivery(cursor: "1", deviceId: device, recordId: record.recordId, envelope: record.envelope)
        let page = FinanceInbox.Page(records: [delivery], nextCursor: "1", highWater: "1", hasMore: false)
        try await next.receivePage(scope: next.session.scope, after: "0", data: JSONEncoder().encode(page))
        let verified = try await next.sendEntity(access: updated, transport: client)
        XCTAssertEqual(verified, .verified)
        do {
            _=try await next.confirmSharedHistory(id:stale.id,reentered:stale.material,includeFrozen:true)
            XCTFail("changed evidence")
        } catch FinanceError.stale {}
        let proof=try await next.beginReviewedBackup(includingOriginals:false,access:updated)
        let sealed=try await next.confirmSharedHistory(id:proof.id,reentered:proof.material,includeFrozen:true)
        XCTAssertEqual(try codec.readFrozen(sealed,material:proof.material).receipts?.first?.verified,true)
        XCTAssertEqual(received.receipts?.first?.verified,false)
        let copy = try await next.beginLocalBackup(includingOriginals: true)
        XCTAssertEqual(copy.preview.frozenVerified, 1)
        XCTAssertEqual(copy.preview.frozenAwaiting, 0)
        let archive = try await next.confirmLocalBackup(id: copy.id, reentered: copy.material)
        let restore = try await next.prepareReadOnlyRestore(archive, material: copy.material)
        try await next.confirmReadOnlyRestore(id: restore.id)
        let read = try await next.openReadOnlyCopy(id: restore.id, material: copy.material)
        XCTAssertEqual(read.summary.frozenVerified, 1)
        let done = try await next.sendEntity(access: updated, transport: client)
        XCTAssertNil(done)
        let offered = await server.offered
        XCTAssertEqual(offered, [record])
        updated.revoke()
        do { _ = try await next.sendEntity(access: updated, transport: client); XCTFail() } catch {}
    }

    func testMixedBookAndGroupedChoice() async throws {
        let local = try service(), access = grant(local)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        var packets = try sample.operations.prefix(3).map { try JSONEncoder().encode($0) }
        packets.append(Data(String(decoding: packets[0], as: UTF8.self).replacingOccurrences(of: seed.bookID, with: financeID()).utf8))
        packets.append(try JSONEncoder().encode(["book_id":seed.bookID,"kind":"posting.create"]))
        let deliveries = try packets.enumerated().map { index, body -> FinanceInbox.Delivery in
            let frame = try FinanceRecord.seal(body, owner: "42", epoch: "1", version: "1", key: keys["1"]!)
            return .init(cursor: String(index+1), deviceId: device, recordId: frame.recordId, envelope: frame.envelope)
        }
        let page = FinanceInbox.Page(records: deliveries, nextCursor: "5", highWater: "5", hasMore: false)
        try await local.receivePage(scope: local.session.scope, after: "0", data: JSONEncoder().encode(page))
        let draft = try await local.prepareEntityChoice(sample.operations[2].op_id, access: access)
        XCTAssertEqual(draft.before.conflicts.count, 2)
        XCTAssertTrue(draft.after.conflicts.isEmpty)
        _ = try await local.confirmEntity(draft.ticket, access: access)
        let result = try await local.inspectEntities(access)
        XCTAssertTrue(result.values.values.contains { $0.value == "餐饮120" })
    }

    func testReceiptCandidatesKeepDuplicatesAndBindVersion() async throws {
        let local = try service()
        for _ in 0..<2 {
            let row = try Posting(id: financeID(), business_date: "2024-02-29", entries: [Entry("food", 3800), Entry("bank", -3800)])
            let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                                   changes: [Revision(txID: row.id, parent: nil, replacement: row)])
            let preview = try await local.prepare(command)
            _ = try await local.confirmFromNativeView(preview)
        }
        let text = "日期：2024-02-29\n方向：支出\n金额：38.00"
        let doc = try await local.prepareOriginal(Data(text.utf8))
        try await local.confirmOriginal(doc.id)
        let current = try await local.snapshot()
        let body = try await local.previewOriginalText(doc.id)
        XCTAssertEqual(ReceiptFields.matching(body, in: current).count, 2)
        XCTAssertTrue(ReceiptFields.matching("第 1 页\n日期：2024-02-29\n第 2 页\n方向：支出\n金额：38.00",in:current).isEmpty)
        XCTAssertEqual(ReceiptFields.matching("第 1 页\n"+body+"\n第 2 页\n其他附件",in:current).count,2)
        XCTAssertTrue(ReceiptFields.matching(body+"\n日期：?", in: current).isEmpty)
        let tx = try XCTUnwrap(current.ledger.transactions.first)
        do { _ = try await local.prepareOriginalLink(doc.id, transaction: tx.id, attaching: true, expected: financeID()); XCTFail() }
        catch FinanceError.stale {}
    }

    func testOneTimeBudgetGrantAndMissingData() async throws {
        let local = try service()
        let budget = MonthlyBudget(id: financeID(), firstMonth: "2024-01", lastMonth: "2024-02", expense: nil,
                                   cap: 5000, carryPositive: true)
        let draft = try await local.prepareBudget(budget)
        _ = try await local.confirmFromNativeView(draft)
        func approve(_ field: LocalMetric) async throws -> String {
            try await local.authorizeLocalQuestionFromNativeView(field, month: "2024-02", book: seed.bookID, revision: 1)
        }
        let approved = try await approve(.budget)
        let value = try await local.oneTimeLocalAnswer(approved)
        XCTAssertEqual(value.amount, 10000)
        XCTAssertTrue(value.basis.contains("净支出"))
        do { _ = try await local.oneTimeLocalAnswer(approved); XCTFail() } catch {}
        let revoked = try await approve(.budget)
        await local.revokeSummaryAccess()
        do { _ = try await local.oneTimeLocalAnswer(revoked); XCTFail() } catch {}
        let status = await local.requestSummary(scope: local.session.scope, book: seed.bookID, grant: nil)
        XCTAssertNil(status.card_ref)
        for field in [LocalMetric.claims, .cost, .market] {
            let ticket = try await approve(field)
            do { _ = try await local.oneTimeLocalAnswer(ticket); XCTFail() } catch {}
        }
        let stale = try await approve(.budget)
        await local.lock()
        do { _ = try await local.oneTimeLocalAnswer(stale); XCTFail() } catch {}
    }

    func testSiblingRefundInvalidatesConfirmation() async throws {
        let local = try service(), access = grant(local)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-refund-v1", withExtension: "json"))
        struct Sample: Decodable { let operations: [EntityStream.Edit] }
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        for packet in packets.prefix(4) {
            let review = try await local.prepareEntity(packet, access: access)
            _ = try await local.confirmEntity(review.ticket, access: access)
        }
        do { _ = try await local.reviewEntityDelivery(limit:1,access:access); XCTFail() } catch FinanceError.stale {}
        let server = Server()
        let transport = SyntheticFinancePull(scope:local.session.scope,signer:signer) { try await server.transport($0) }
        do { _ = try await local.sendEntity(access:access,transport:transport); XCTFail() } catch FinanceError.stale {}
        let offered = await server.offered
        XCTAssertTrue(offered.isEmpty)
        let raised=String(decoding:packets[4],as:UTF8.self).replacingOccurrences(of:"100",with:"190")
        XCTAssertNotEqual(Data(raised.utf8),packets[4])
        do { _=try await local.prepareEntity(Data(raised.utf8),access:access); XCTFail() } catch FinanceError.stale {}
        let draft = try await local.prepareEntity(packets[4], access: access)
        let record = try FinanceRecord.seal(packets[5], owner: "42", epoch: "1", version: "1", key: keys["1"]!)
        let item = FinanceInbox.Delivery(cursor: "1", deviceId: device, recordId: record.recordId, envelope: record.envelope)
        let page = FinanceInbox.Page(records: [item], nextCursor: "1", highWater: "1", hasMore: false)
        try await local.receivePage(scope: local.session.scope, after: "0", data: JSONEncoder().encode(page))
        do { _ = try await local.confirmEntity(draft.ticket, access: access); XCTFail() } catch FinanceError.stale {}
        let revised = try await local.prepareEntity(packets[4], access: access)
        _ = try await local.confirmEntity(revised.ticket, access: access)
        _ = try await local.reviewEntityDelivery(limit:1,access:access)
    }

    func testEncryptedEntityResolutionRechecksChangedHeads() async throws {
        let local = try service(), access = grant(local)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "entity-stream-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(EntityStreamTests.Sample.self, from: Data(contentsOf: url))
        let packets = try sample.operations.map { try JSONEncoder().encode($0) }
        func receive(_ index: Int, after: Int) async throws {
            let record = try FinanceRecord.seal(packets[index], owner: "42", epoch: "1", version: "1", key: keys["1"]!)
            let cursor = String(after + 1)
            let item = FinanceInbox.Delivery(cursor: cursor, deviceId: device, recordId: record.recordId, envelope: record.envelope)
            let page = FinanceInbox.Page(records: [item], nextCursor: cursor, highWater: cursor, hasMore: false)
            try await local.receivePage(scope: local.session.scope, after: String(after), data: JSONEncoder().encode(page))
        }
        for (i,n) in [2,0,1].enumerated() { try await receive(n, after: i) }
        let stale = try await local.prepareEntity(packets[3], access: access)
        XCTAssertEqual(stale.before.conflicts.count, 2)
        try await receive(4, after: 3)
        do { _ = try await local.confirmEntity(stale.ticket, access: access); XCTFail() } catch FinanceError.stale {}
        try await receive(3, after: 4)
        let final = try await local.prepareEntity(packets[5], access: access)
        _ = try await local.confirmEntity(final.ticket, access: access)
        await local.lock()
        let reopened = try service()
        let restored = try await reopened.inspectEntities(grant(reopened))
        XCTAssertTrue(restored.conflicts.isEmpty)
        XCTAssertTrue(restored.values.values.contains { $0.value == "餐饮115" })
        let journal = try await reopened.snapshot()
        XCTAssertTrue(journal.history.isEmpty)
    }

    func testPostingTransportRejectsConflictingReceivedIdentities() async throws {
        for variant in ["alias","operation","command","entity","import","occupied"] {
            let local=try service(at:root.appendingPathComponent(financeID()))
            let access=grant(local), server=Server()
            let row=try Posting(id:financeID(),business_date:"2024-02-29",entries:[Entry("food",3800),Entry("bank",-3800)])
            let command=Mutation(requestID:financeID(),bookID:seed.bookID,currency:.CNY,
                                 changes:[Revision(txID:row.id,parent:nil,replacement:row)])
            let draft=try await local.preparePostingForSending(command,access:access)
            let id=try await local.confirmFromNativeView(draft)
            let plain=try PostingOutbox.packet(command,operation:id)
            var object=try XCTUnwrap(JSONSerialization.jsonObject(with:plain) as? [String:Any])
            if variant != "operation" { object["op_id"]=financeID() }
            if variant=="entity" { object["kind"]="entity.write" }
            if variant=="import" { object["kind"]="import.part" }
            if variant=="command" || variant=="operation" { object["body"]=["currency":"USD"] }
            let peer=try FinanceRecord.seal(JSONSerialization.data(withJSONObject:object),owner:"42",epoch:"1",
                                            version:"1",key:XCTUnwrap(keys["1"]))
            let page=FinanceInbox.Page(records:[.init(cursor:"1",deviceId:financeID(),recordId:peer.recordId,envelope:peer.envelope)],
                                       nextCursor:"1",highWater:"1",hasMore:false)
            try await local.receivePage(scope:local.session.scope,after:"0",data:JSONEncoder().encode(page))
            if variant=="alias" { await server.replaceHistory([peer]) }
            let client=SyntheticFinancePull(scope:local.session.scope,signer:signer) { try await server.transport($0) }
            do {
                let state=try await local.sendPosting(id,access:access,transport:client)
                XCTAssertEqual(variant,"alias")
                XCTAssertEqual(state,.receipt)
            } catch { XCTAssertNotEqual(variant,"alias") }
            let sent=await server.offered
            XCTAssertEqual(sent.count,["alias","occupied"].contains(variant) ? 1:0)
            await local.lock()
        }
    }

    func testSingleCreationLostAcknowledgementAndAuthenticatedEcho() async throws {
        let local = try service(), server = Server()
        let row = try Posting(id: financeID(), business_date: "2024-02-29", entries: [Entry("food", 3800), Entry("bank", -3800)],
                              privateMerchant:"本机商户甲")
        let command = Mutation(requestID: financeID(), bookID: seed.bookID, currency: .CNY,
                               changes: [Revision(txID: row.id, parent: nil, replacement: row)])
        let body=try PostingOutbox.packet(command,operation:financeID())
        XCTAssertFalse(String(decoding:body,as:UTF8.self).contains("本机商户甲"))
        let denied = grant(local)
        let old = try await local.preparePostingForSending(command, access: denied)
        denied.revoke()
        do { _ = try await local.confirmFromNativeView(old); XCTFail() } catch {}
        let access = grant(local)
        let draft = try await local.preparePostingForSending(command, access: access)
        let id = try await local.confirmFromNativeView(draft)
        let transport = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        await server.interruptAfterAccepting()
        do { _ = try await local.sendPosting(id, access: access, transport: transport); XCTFail() } catch is CancellationError {}
        await local.lock()
        let next = try service(reopen: true), updated = grant(next, version: 2)
        let client = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let status = try await next.sendPosting(id, access: updated, transport: client)
        XCTAssertEqual(status, .receipt)
        let posted = await server.offered
        XCTAssertEqual(posted.count, 1)
        let record = try XCTUnwrap(posted.first)
        let delivery = FinanceInbox.Delivery(cursor: "1", deviceId: device, recordId: record.recordId, envelope: record.envelope)
        let page = FinanceInbox.Page(records: [delivery], nextCursor: "1", highWater: "1", hasMore: false)
        try await next.receivePage(scope: next.session.scope, after: "0", data: JSONEncoder().encode(page))
        let feed=try await next.inboxSnapshot()
        XCTAssertThrowsError(try feed.validateReceipt(2,record:record,device:device))
        XCTAssertThrowsError(try feed.validateReceipt(1,record:record,device:financeID()))
        let verified = try await next.sendPosting(id, access: updated, transport: client)
        XCTAssertEqual(verified, .verified)
        let progress = try await next.syncProgress(scope: next.session.scope, book: seed.bookID)
        XCTAssertEqual(progress.pendingSeal, 0)
        XCTAssertEqual(progress.postingCounts, ["verified": 1])
        let latest = try await next.snapshot()
        XCTAssertEqual(latest.history.count, 1)
        XCTAssertEqual(try latest.summary().expense, 3800)
        XCTAssertEqual(latest.ledger.transactions.first?.privateMerchant,"本机商户甲")
        let postingCopy=try await next.beginReviewedBackup(includingOriginals:false,access:updated,includeDispatch:true)
        XCTAssertEqual(postingCopy.preview.dispatchReceipts,1)
        let saved=try await next.confirmLocalBackup(id:postingCopy.id,reentered:postingCopy.material)
        let restored=try await next.previewLocalBackup(saved,material:postingCopy.material)
        XCTAssertEqual(restored.dispatchCount,1)
        updated.revoke()
        do { _ = try await next.sendPosting(id, access: updated, transport: client); XCTFail() } catch {}
    }

    func testPersistedSenderIdentityAndReceiverCompatibility() async throws {
        let local = try service(), access = grant(local)
        let operation = try await confirm(local, access, count: 501)
        var queue = try await local.stagedUpload(operation, access: access)
        XCTAssertEqual(queue.records.count, 2)
        XCTAssertTrue(queue.cursors.isEmpty)
        let active = try await local.snapshot()
        let imported = try XCTUnwrap(active.history[queue.command])
        XCTAssertEqual(imported.id, operation)
        XCTAssertEqual(imported.command.walletImport?.sendBinding?.batch, queue.binding.batch)
        let dispatchDraft=try await local.beginReviewedBackup(includingOriginals:false,access:access,includeDispatch:true)
        XCTAssertEqual(dispatchDraft.preview.dispatchCount,2)
        XCTAssertEqual(dispatchDraft.preview.dispatchReceipts,0)
        let dispatchCopy=try await local.confirmLocalBackup(id:dispatchDraft.id,reentered:dispatchDraft.material)
        let dispatchReview=try await local.previewLocalBackup(dispatchCopy,material:dispatchDraft.material)
        XCTAssertEqual(dispatchReview.dispatchCount,2)
        XCTAssertThrowsError(try queue.addManifest(scope: local.session.scope, journal: active, access: access))
        try queue.acknowledge(1)
        XCTAssertThrowsError(try queue.addManifest(scope: local.session.scope, journal: active, access: access))
        try queue.acknowledge(2)
        try queue.addManifest(scope: local.session.scope, journal: active, access: access)
        var receiver = try ImportBatchProjection(seed: seed)
        for (index, record) in queue.records.enumerated() {
            let data = try record.open(owner: "42", epoch: "1", key: XCTUnwrap(keys["1"]))
            let event = try ImportBatchEvent(data)
            XCTAssertEqual(event.header.operation, operation)
            XCTAssertEqual(event.header.command, queue.command)
            XCTAssertEqual(event.header.batch, queue.binding.batch)
            switch event.payload {
            case .part(let i, let part):
                XCTAssertEqual(i, index)
                XCTAssertEqual(part.rows.count, index == 0 ? 500 : 1)
            case .commit(_, let ids):
                XCTAssertEqual(index, 2)
                XCTAssertEqual(ids, queue.records.prefix(2).map(\.recordId))
            default: XCTFail()
            }
            _ = try receiver.consume(event, recordID: record.recordId)
        }
        XCTAssertEqual(try receiver.journal.summary(), try active.summary())
        XCTAssertEqual(receiver.journal.ledger.transactions, active.ledger.transactions)
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let ciphertext = try Data(contentsOf: url)
            for field in ["import.part", "wallet01", queue.binding.batch, operation, queue.records[0].recordId] {
                XCTAssertNil(ciphertext.range(of: Data(field.utf8)))
            }
        }
        await local.lock()
        let reopened = try service(reopen: true)
        do { _ = try await reopened.stagedUpload(operation, access: access); XCTFail() } catch {}
        let next = try await reopened.stagedUpload(operation, access: grant(reopened))
        XCTAssertEqual(Array(queue.records.prefix(2)), next.records)
        let wrong = try service(epoch: "2")
        do { _ = try await wrong.stagedUpload(operation, access: grant(wrong)); XCTFail() } catch {}
        let (_, review) = try await reopened.reviewWithdrawal(operation, revision: 1)
        _ = try await reopened.confirmFromNativeView(XCTUnwrap(review))
        do { _ = try await reopened.stagedUpload(operation, access: grant(reopened)); XCTFail() } catch {}
    }

    func testDisabledRevokedAndLocalOnlyCannotEnroll() async throws {
        let local = try service()
        let picked = try await local.syntheticWallet(rows(2))
        do { _ = try await local.reviewWalletForSending(id: picked.id, mapping: mapping, access: grant(local, enabled: false)); XCTFail() } catch {}
        let access = grant(local)
        let tentative = try await local.reviewWalletForSending(id: picked.id, mapping: mapping, access: access)
        let preview = try XCTUnwrap(tentative.approval)
        access.revoke()
        do { _ = try await local.confirmFromNativeView(preview); XCTFail() } catch {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        do { _ = try await local.prepare(preview.command); XCTFail() } catch {}
        let again = try await local.syntheticWallet(rows(2))
        let review = try await local.reviewWallet(id: again.id, mapping: mapping)
        let op = try await local.confirmFromNativeView(XCTUnwrap(review.approval))
        do { _ = try await local.stagedUpload(op, access: grant(local)); XCTFail() } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["ledger"])
    }

    private actor Server {
        var accepted = [FinanceRecord]()
        var offered = [FinanceRecord]()
        var probes = [String]()
        var failNext = false
        var loseReceipt = false
        func replaceHistory(_ records: [FinanceRecord]) { accepted = records }
        func interrupt() { failNext = true }
        func interruptAfterAccepting() { loseReceipt = true }
        func transport(_ request: SyntheticFinancePull.Request) throws -> Data {
            func wrap(_ value: Any) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["code": 0, "data": value])
            }
            if request.path.hasSuffix("/challenge") {
                return try wrap(["userId": "42", "epoch": "1", "challenge": financeID()])
            }
            XCTAssertNotNil(request.headers["X-Finance-Signature"])
            if request.path.hasSuffix("/lookup") {
                struct Lookup: Decodable { let recordIds: [String] }
                let lookup = try JSONDecoder().decode(Lookup.self, from: request.body)
                probes.append(contentsOf: lookup.recordIds)
                if let i = accepted.firstIndex(where: { $0.recordId == lookup.recordIds.first }) {
                    let record = accepted[i], e = record.envelope
                    let data = Data(#"{"alg":"\#(e.alg)","keyVersion":"\#(e.keyVersion)","nonce":"\#(e.nonce)","ciphertext":"\#(e.ciphertext)"}"#.utf8)
                    let digest = Data(SHA256.hash(data: data)).base64EncodedString()
                    return try wrap(["records": [["recordId": record.recordId, "cursor": String(i + 1), "digest": digest]]])
                }
                return try wrap(["records": []])
            }
            if request.method == "GET",request.path.contains("/pull?") {
                let record = try XCTUnwrap(accepted.last)
                let cursor = String(accepted.count)
                let device = try XCTUnwrap(request.headers["X-Finance-Device"])
                let page = FinanceInbox.Page(records:[.init(cursor:cursor,deviceId:device,recordId:record.recordId,envelope:record.envelope)],
                                             nextCursor:cursor,highWater:cursor,hasMore:false)
                return try wrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(page)))
            }
            XCTAssertTrue(request.path.hasSuffix("/push"))
            struct Push: Decodable { let records: [FinanceRecord] }
            let body = try JSONDecoder().decode(Push.self, from: request.body)
            XCTAssertEqual(body.records.count, 1)
            let record = try XCTUnwrap(body.records.first)
            offered.append(record)
            if failNext {
                failNext = false
                throw CancellationError()
            }
            accepted.append(record)
            if loseReceipt {
                loseReceipt = false
                throw CancellationError()
            }
            return try wrap(["results": [["recordId": record.recordId, "status": "accepted", "cursor": String(accepted.count)]]])
        }
    }

    private func prohibitReissueAfterInterruption(cancel: Bool) async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 2)
        if cancel {
            let draft = try await local.reviewImportCancellation(op, access: access)
            try await local.confirmImportCancellation(draft.id, access: access)
        }
        let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        await server.interrupt()
        do { _ = try await local.sendImport(op, access: access, transport: client); XCTFail() } catch is CancellationError {}
        let pending = try await local.stagedUpload(op, access: access)
        XCTAssertTrue(pending.uncertain)
        await local.lock()
        let next = try service(reopen: true), updated = grant(next, version: 2)
        let second = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        do { _ = try await next.sendImport(op, access: updated, transport: second); XCTFail() } catch FinanceError.denied {}
        let after = try await next.stagedUpload(op, access: updated)
        XCTAssertEqual(after, pending)
        let offered = await server.offered, probes = await server.probes
        XCTAssertEqual(offered, [pending.records[0]])
        XCTAssertEqual(probes, [pending.records[0].recordId])
    }

    func testInterruptedPartCannotChangeIDAfterReopen() async throws {
        try await prohibitReissueAfterInterruption(cancel: false)
    }

    func testInterruptedCancellationCannotChangeIDAfterReopen() async throws {
        try await prohibitReissueAfterInterruption(cancel: true)
    }

    func testBatchIdentityCollisionPreventsBothSendAndCancel() async throws {
        let local=try service(),access=grant(local),server=Server()
        let op=try await confirm(local,access,count:501)
        let queue=try await local.stagedUpload(op,access:access)
        let review=try await local.reviewImportCancellation(op,access:access)
        let client=SyntheticFinancePull(scope:local.session.scope,signer:signer) { try await server.transport($0) }
        for field in ["op_id","command_id","batch_id","different"] {
            var body=["kind":"posting.create","op_id":financeID(),"command_id":financeID(),"book_id":seed.bookID]
            if field=="different" { body["book_id"]=financeID();body["op_id"]=op }
            else { body[field]=field=="op_id" ? op : field=="command_id" ? queue.command : queue.binding.batch }
            let peer=try FinanceRecord.seal(JSONEncoder().encode(body),owner:"42",epoch:"1",version:"1",key:XCTUnwrap(keys["1"]))
            let page=FinanceInbox.Page(records:[.init(cursor:"1",deviceId:financeID(),recordId:peer.recordId,envelope:peer.envelope)],
                                       nextCursor:"1",highWater:"1",hasMore:false)
            let bytes=try JSONEncoder().encode(page)
            let sample=try service(at:root.appendingPathComponent(financeID()))
            try await sample.receivePage(scope:sample.session.scope,after:"0",data:bytes)
            let feed=try await sample.inboxSnapshot()
            if field=="different" { try queue.validateFeed(feed,keys:keys) }
            else { XCTAssertThrowsError(try queue.validateFeed(feed,keys:keys)) }
            if field=="batch_id" { try await local.receivePage(scope:local.session.scope,after:"0",data:bytes) }
        }
        do { try await local.confirmImportCancellation(review.id,access:access);XCTFail() } catch {}
        do { _=try await local.sendImport(op,access:access,transport:client);XCTFail() } catch {}
        let sent=await server.offered
        XCTAssertTrue(sent.isEmpty)
        let retained=try await local.stagedUpload(op,access:access)
        XCTAssertEqual(retained,queue)
    }

    func testCancellationPersistsAfterLostReceiptAndKeepsLocalRows() async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 501)
        let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        let stale = try await local.reviewImportCancellation(op, access: access)
        _ = try await local.sendImport(op, access: access, transport: client, budget: 1)
        do { try await local.confirmImportCancellation(stale.id, access: access); XCTFail() } catch {}
        let draft = try await local.reviewImportCancellation(op, access: access)
        XCTAssertEqual(draft.received, 1)
        try await local.confirmImportCancellation(draft.id, access: access)
        do { try await local.confirmImportCancellation(draft.id, access: access); XCTFail() } catch {}
        await server.interruptAfterAccepting()
        do { _ = try await local.sendImport(op, access: access, transport: client); XCTFail() } catch is CancellationError {}
        await local.lock()
        let next = try service(reopen: true), updated = grant(next, version: 2)
        let second = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let result = try await next.sendImport(op, access: updated, transport: second)
        XCTAssertTrue(result.complete && result.cancelling)
        XCTAssertEqual(result.cursors, [1, 2])
        let offered = await server.offered
        XCTAssertEqual(offered, result.records)
        let body = try result.records[1].open(owner: "42", epoch: "1", key: XCTUnwrap(keys["1"]))
        guard case .cancel = try ImportBatchEvent(body).payload else { return XCTFail() }
        let journal = try await next.snapshot()
        XCTAssertEqual(journal.ledger.transactions.count, 501)
        do { _ = try await next.reviewImportCancellation(op, access: updated); XCTFail() } catch {}
    }

    func testRotateAfterLostReceiptRetainsAcceptedPart() async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 2)
        let initial = try await local.stagedUpload(op, access: access)
        let first = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        await server.interruptAfterAccepting()
        do { _ = try await local.sendImport(op, access: access, transport: first); XCTFail() } catch is CancellationError {}
        await local.lock()
        let next = try service(reopen: true)
        let client = SyntheticFinancePull(scope: next.session.scope, signer: signer) { try await server.transport($0) }
        let result = try await next.sendImport(op, access: grant(next, version: 2), transport: client)
        XCTAssertEqual(result.cursors, [1, 2])
        XCTAssertEqual(result.records.first, initial.records.first)
        XCTAssertEqual(result.records.last?.envelope.keyVersion, "2")
        let actual = await server.offered
        XCTAssertEqual(actual, result.records)
        let lookup = await server.probes
        XCTAssertEqual(lookup, [initial.records[0].recordId])
        let manifest = try result.records[1].open(owner: "42", epoch: "1", key: XCTUnwrap(keys["2"]))
        guard case let .commit(_, ids) = try ImportBatchEvent(manifest).payload else { return XCTFail() }
        XCTAssertEqual(ids, [initial.records[0].recordId])
    }

    func testRetryAndRotationReferenceFinalPartIDs() async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 501)
        let initial = try await local.stagedUpload(op, access: access)
        func client(_ host: FinanceService) -> SyntheticFinancePull {
            SyntheticFinancePull(scope: host.session.scope, signer: signer) { try await server.transport($0) }
        }
        await server.interrupt()
        do { _ = try await local.sendImport(op, access: access, transport: client(local)); XCTFail() } catch is CancellationError {}
        let uncertain = try await local.stagedUpload(op, access: access)
        XCTAssertTrue(uncertain.uncertain)
        XCTAssertEqual(initial.records, uncertain.records)
        await local.lock()
        let second = try service(reopen: true)
        let first = try await second.sendImport(op, access: grant(second), transport: client(second), budget: 1)
        XCTAssertEqual(first.cursors, [1])
        XCTAssertEqual(first.records.count, 2)
        let attempts = await server.offered
        XCTAssertEqual(attempts, [initial.records[0], initial.records[0]])
        await second.lock()
        let third = try service(reopen: true), updated = grant(third, version: 2)
        let complete = try await third.sendImport(op, access: updated, transport: client(third))
        XCTAssertEqual(complete.cursors, [1, 2, 3])
        XCTAssertEqual(complete.records[0], initial.records[0])
        XCTAssertNotEqual(complete.records[1].recordId, initial.records[1].recordId)
        XCTAssertEqual(complete.records.map { $0.envelope.keyVersion }, ["1", "2", "2"])
        let ids = await server.probes
        XCTAssertEqual(ids, initial.records.map(\.recordId))
        let manifest = try complete.records[2].open(owner: "42", epoch: "1", key: XCTUnwrap(keys["2"]))
        let event = try ImportBatchEvent(manifest)
        guard case let .commit(_, finalIDs) = event.payload else { return XCTFail() }
        XCTAssertEqual(finalIDs, complete.records.prefix(2).map(\.recordId))
        XCTAssertEqual(event.header.operation, op)
        XCTAssertEqual(event.header.batch, initial.binding.batch)
        await third.lock()
        let final = try service(reopen: true)
        let saved = try await final.sendImport(op, access: grant(final, version: 2), transport: client(final))
        XCTAssertTrue(saved.complete)
        let offered = await server.accepted
        XCTAssertEqual(offered, complete.records)
    }

    func testRevokedAfterChallengeCannotPush() async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 1)
        let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { request in
            let data = try await server.transport(request)
            if request.path.hasSuffix("/challenge") { access.revoke() }
            return data
        }
        do { _ = try await local.sendImport(op, access: access, transport: client); XCTFail() } catch {}
        let sent = await server.offered
        XCTAssertTrue(sent.isEmpty)
        let next = try await local.stagedUpload(op, access: grant(local))
        XCTAssertTrue(next.cursors.isEmpty)
        XCTAssertTrue(next.uncertain)
    }

    func testDisputeApprovalAndWithdrawalAreBoundToExactCandidates() async throws {
        func batch(_ price: String) async throws -> [FinanceRecord] {
            let local = try service(at: root.appendingPathComponent(financeID()))
            let access = grant(local), server = Server()
            let bytes = try String(decoding: rows(1), as: UTF8.self).replacingOccurrences(of: "¥1.00", with: "¥" + price)
            let picked = try await local.syntheticWallet(Data(bytes.utf8))
            let review = try await local.reviewWalletForSending(id: picked.id, mapping: mapping, access: access)
            let op = try await local.confirmFromNativeView(XCTUnwrap(review.approval))
            let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
            let result = try await local.sendImport(op, access: access, transport: client)
            await local.lock()
            return result.records
        }
        let a = try await batch("1.00"), b = try await batch("1.01"), c = try await batch("1.02")
        let pair = ImportSourceReview.Inputs(deliveries: [a,b], keys: keys)
        let more = ImportSourceReview.Inputs(deliveries: [c,b,a], keys: keys)
        let local = try service()
        let start = try await local.inspectSources(pair)
        let group = try XCTUnwrap(start.review.groups.first)
        let id = try XCTUnwrap(group.disputed.first { $0.amount == 101 }?.operation)
        let mixed = try service(at: root.appendingPathComponent(financeID()))
        let access = grant(mixed)
        func receive(_ record: FinanceRecord, _ n: Int) async throws {
            let cursor = String(n+1)
            let item = FinanceInbox.Delivery(cursor: cursor, deviceId: device, recordId: record.recordId, envelope: record.envelope)
            let page = FinanceInbox.Page(records: [item], nextCursor: cursor, highWater: cursor, hasMore: false)
            try await mixed.receivePage(scope: mixed.session.scope, after: String(n), data: JSONEncoder().encode(page))
        }
        for (i,item) in (a+b).reversed().enumerated() { try await receive(item, i) }
        let choose = try await mixed.prepareSharedSource(group, selected: id, access: access)
        XCTAssertEqual(try choose.after.verifiedImports?.reviewedTotal(choose.after), 101)
        _ = try await mixed.confirmEntity(choose.ticket, access: access)
        let remove = try await mixed.prepareSharedSource(group, selected: "", access: access)
        XCTAssertEqual(try remove.after.verifiedImports?.reviewedTotal(remove.after), 0)
        try await receive(c[0], a.count+b.count)
        do { _ = try await mixed.confirmEntity(remove.ticket, access: access); XCTFail() } catch FinanceError.stale {}
        try await receive(c[1], a.count+b.count+1)
        let current = try await mixed.inspectEntities(access)
        XCTAssertEqual(try current.verifiedImports?.reviewedTotal(current), 0)
        let target = try XCTUnwrap(current.verifiedImports?.groups.first)
        let latest = try XCTUnwrap(target.disputed.first { $0.amount == 102 })
        let next = try await mixed.prepareSharedSource(target, selected: latest.operation, access: access)
        _ = try await mixed.confirmEntity(next.ticket, access: access)
        let backup = try await mixed.beginReviewedBackup(includingOriginals: true, access: access)
        XCTAssertEqual(backup.preview.frozenReview, 102)
        let bytes = try await mixed.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let isolated = try await mixed.prepareReadOnlyRestore(bytes, material: backup.material)
        try await mixed.confirmReadOnlyRestore(id: isolated.id)
        let opened = try await mixed.openReadOnlyCopy(id: isolated.id, material: backup.material)
        XCTAssertEqual(opened.summary.frozenReview, 102)
        let lab = try WritableBranches(session: mixed.session, root: root.appendingPathComponent("mixed"),
                                       master: master, book: seed.bookID)
        let activated = try await lab.prepare(bytes, material: backup.material)
        try await lab.confirm(activated.token)
        let branch = try await lab.current()
        let repeated = try await branch.beginLocalBackup()
        XCTAssertEqual(repeated.preview.frozenReview, 102)
        _ = try await branch.confirmLocalBackup(id: repeated.id, reentered: repeated.material)
        let sourceEntity = try SourceRevision.entity(target.source)
        do { _ = try await lab.prepareLocalSource(sourceEntity,selected:financeID()); XCTFail() } catch {}
        let restoreFirst = try await lab.prepareLocalSource(sourceEntity,selected:id)
        XCTAssertTrue(restoreFirst.detail.contains("102 → 101"))
        try await lab.confirmLocal(restoreFirst.token)
        let withdraw = try await lab.prepareLocalSource(sourceEntity,selected:"")
        XCTAssertTrue(withdraw.detail.contains("101 → 0"))
        try await lab.confirmLocal(withdraw.token)
        do { _ = try await lab.prepareLocalSource(sourceEntity,selected:""); XCTFail() } catch {}
        let changedBranch = try await lab.current()
        let copyDraft = try await changedBranch.beginLocalBackup(includingOriginals:true)
        XCTAssertEqual(copyDraft.preview.frozenReview,0)
        let exported = try await changedBranch.confirmLocalBackup(id:copyDraft.id,reentered:copyDraft.material)
        let renewed = try await lab.prepare(exported,material:copyDraft.material)
        try await lab.confirm(renewed.token)
        let repick = try await lab.prepareLocalSource(sourceEntity,selected:latest.operation)
        XCTAssertTrue(repick.detail.contains("0 → 102"))
        try await lab.close()
        let untouched = try await mixed.snapshot()
        XCTAssertTrue(untouched.history.isEmpty)
        await mixed.lock()
        let stale = try await local.previewSource(pair, source: group.source, selected: id)
        do { try await local.confirmSource(stale,input: more); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await local.previewSource(pair, source: group.source, selected: id)
        await local.cancelSource(cancelled)
        do { try await local.confirmSource(cancelled,input: pair); XCTFail() } catch FinanceError.stale {}
        let approved = try await local.previewSource(pair, source: group.source, selected: id)
        await local.cancelSource(cancelled)
        XCTAssertEqual(approved.before, 0)
        XCTAssertEqual(approved.after, 101)
        try await local.confirmSource(approved,input: pair)
        await local.lock()
        let again = try service()
        let saved = try await again.inspectSources(pair)
        XCTAssertEqual(saved.total, 101)
        let changed = try await again.inspectSources(more)
        XCTAssertEqual(changed.total, 0)
        let undo = try await again.previewSource(pair, source: group.source, selected: nil)
        try await again.confirmSource(undo,input: pair)
        let end = try await again.inspectSources(pair)
        XCTAssertEqual(end.total, 0)
        XCTAssertEqual(end.history.count, 2)
        let active = try await again.snapshot()
        XCTAssertTrue(active.history.isEmpty)
    }

    func testConfirmedEnvelopesAndInterop() async throws {
        let local = try service(), access = grant(local), server = Server()
        let op = try await confirm(local, access, count: 501)
        let client = SyntheticFinancePull(scope: local.session.scope, signer: signer) { try await server.transport($0) }
        let sent = try await local.sendImport(op, access: access, transport: client)
        XCTAssertTrue(sent.complete)
        XCTAssertEqual(sent.cursors, [1, 2, 3])
        let records = await server.accepted
        XCTAssertEqual(records, sent.records)
        guard let path = ProcessInfo.processInfo.environment["CONNOR_IMPORT_INTEROP"] else { return }
        let folder = URL(fileURLWithPath: path)
        let own = folder.appendingPathComponent("mac.json")
        if !FileManager.default.fileExists(atPath: own.path) {
            try JSONEncoder().encode(records).write(to: own, options: .withoutOverwriting)
            return
        }
        var batches = [[FinanceRecord]]()
        for name in ["mac", "ios", "linux", "windows", "android", "harmony"] {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
            let records = try JSONDecoder().decode([FinanceRecord].self, from: bytes)
            XCTAssertEqual(records.count, 3)
            batches.append(records)
            let scope = FinanceSession.Scope(owner: "42", device: device, session: financeID(), epoch: "1", generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            let destination = root.appendingPathComponent(financeID())
            let service = FinanceService(isolated: seed, file: destination,
                                         session: session, sourceKey: source, testKey: master)
            let deliveries = records.enumerated().map { i, item in
                FinanceInbox.Delivery(cursor: String(i + 1), deviceId: device, recordId: item.recordId, envelope: item.envelope)
            }
            let page = FinanceInbox.Page(records: deliveries, nextCursor: "3", highWater: "3", hasMore: false)
            try await service.receivePage(scope: scope, after: "0", data: JSONEncoder().encode(page))
            let vector = try XCTUnwrap(Bundle.module.url(forResource: "device-package-v1", withExtension: "json"))
            var address = try JSONDecoder().decode(SyntheticDevicePackage.Context.self, from: Data(contentsOf: vector))
            let receiver = Curve25519.KeyAgreement.PrivateKey()
            let publicKey = signer.publicKey.rawRepresentation
            address.signerPublic = publicKey
            address.recipient = device
            address.recipientPublic = receiver.publicKey.rawRepresentation
            func package(_ values: [SymmetricKey]) throws -> DeviceSlot {
                var context = address
                context.version = String(values.count)
                let payload = SyntheticDevicePackage.Content(source: source, keys: values)
                return DeviceSlot(address: context, package: try SyntheticDevicePackage.seal(payload, context: context, signer: signer))
            }
            let access = DeviceSlot.Access(scope: scope, recipient: receiver, trusted: { $0.signerPublic == publicKey })
            let initial = try package([XCTUnwrap(keys["1"])])
            let cancelled = try await service.previewDevice(initial, access: access)
            await service.cancel()
            do { try await service.confirmDevice(cancelled, access: access); XCTFail() } catch FinanceError.stale {}
            let approved = try await service.previewDevice(initial, access: access)
            try await service.confirmDevice(approved, access: access)
            let changed = try package([SymmetricKey(size: .bits256), XCTUnwrap(keys["2"])])
            do { _ = try await service.previewDevice(changed, access: access); XCTFail() } catch FinanceError.stale {}
            let rotated = try package([XCTUnwrap(keys["1"]), XCTUnwrap(keys["2"])])
            let advance = try await service.previewDevice(rotated, access: access)
            XCTAssertEqual(advance.previous, "1")
            try await service.confirmDevice(advance, access: access)
            do { _ = try await service.stageImportRecord(scope: scope, cursor: 1, keys: keys); XCTFail() } catch FinanceError.denied {}
            for cursor: Int64 in [3, 2, 1, 2, 3] {
                _ = try await service.stageImportRecord(scope: scope, cursor: cursor, device: access)
            }
            let projection = try await service.importProjection(scope: scope)
            let id = try ImportBatchEvent(records[2].open(owner: "42", epoch: "1", key: XCTUnwrap(keys["1"]))).header.batch
            XCTAssertEqual(projection.status(id), .committed)
            let review = try await service.reviewImportBatch(id, scope: scope)
            let preview = try XCTUnwrap(review.approval)
            let receipt = try await service.confirmFromNativeView(preview)
            let retry = try await service.confirmFromNativeView(preview)
            XCTAssertEqual(receipt, retry)
            let journal = try await service.snapshot()
            XCTAssertEqual(journal.ledger.transactions.count, 501)
            XCTAssertEqual(journal.history.count, 1)
            XCTAssertEqual(try journal.summary().expense, 50100)
            await service.lock()
            let resumed = try self.service(reopen: true, at: destination)
            let previous = try await resumed.reviewImportBatch(id, scope: resumed.session.scope)
            XCTAssertNil(previous.approval)
            XCTAssertEqual(previous.previous, receipt)
            if ProcessInfo.processInfo.environment["CONNOR_VERIFY_IMPORT_SOURCES"] == "1" {
                let input = try await resumed.syntheticWallet(rows(501))
                let duplicate = try await resumed.reviewWallet(id: input.id, mapping: mapping)
                XCTAssertTrue(duplicate.rows.added.isEmpty, name)
                XCTAssertEqual(duplicate.rows.preview.duplicates.count, 501, name)
                XCTAssertNil(duplicate.approval, name)
            }
            let (plan, removal) = try await resumed.reviewWithdrawal(receipt, revision: 1)
            XCTAssertTrue(plan.review.isEmpty)
            let undo = try XCTUnwrap(removal)
            XCTAssertEqual(undo.command.changes.count, 501)
            XCTAssertEqual(undo.after.expense, 0)
            _ = try await resumed.confirmFromNativeView(undo)
            await resumed.lock()
            let final = try self.service(reopen: true, at: destination)
            let replay = try await final.reviewImportBatch(id, scope: final.session.scope)
            XCTAssertNil(replay.approval)
            XCTAssertEqual(replay.previous, receipt)
            let restored = try await final.snapshot()
            XCTAssertEqual(restored.history.count, 2)
            XCTAssertEqual(try restored.summary().expense, 0)
            let snapshot = try await final.inboxSnapshot()
            XCTAssertEqual(snapshot.deviceSlot, rotated)
            try await final.retireDevice(scope: final.session.scope)
            let blocked = try self.service(reopen: true, at: destination)
            let later = DeviceSlot.Access(scope: blocked.session.scope, recipient: receiver, trusted: { $0.signerPublic == publicKey })
            do { _ = try await blocked.previewDevice(rotated, access: later); XCTFail() } catch FinanceError.denied {}
            await blocked.lock()
        }
        if ProcessInfo.processInfo.environment["CONNOR_VERIFY_IMPORT_SOURCES"] == "1" {
            func inspect(_ input: [[FinanceRecord]]) throws -> ImportSourceReview {
                try ImportSourceReview.compare(input, seed: seed, session: local.session, keys: keys)
            }
            let merged = try inspect(batches)
            XCTAssertEqual(merged.total, 50100)
            XCTAssertEqual(merged.groups.count, 501)
            XCTAssertTrue(merged.groups.allSatisfy {
                $0.aliases.count == 5 && $0.representative?.operation == "01426346-0b41-4d5a-9f88-6b6e8a10a74b"
            })
            XCTAssertEqual(try inspect(Array(batches.reversed()) + [Array(batches[0].reversed())]), merged)
            let group = try XCTUnwrap(merged.groups.first)
            let row = try XCTUnwrap(group.representative)
            let different = ImportSourceReview.Member(operation: row.operation, transaction: row.transaction,
                day: row.day, expense: row.expense, funding: row.funding, amount: 101)
            let conflict = try ImportSourceReview.resolve(group.source, members: group.aliases + [different])
            XCTAssertNil(conflict.representative)
            XCTAssertEqual(conflict.disputed.count, 6)
            XCTAssertThrowsError(try inspect([Array(batches[0].dropLast())]))
            await local.lock()
            XCTAssertThrowsError(try inspect(batches))
        }
        print("Accepted six import batches from authenticated envelopes")
    }
}
#endif
