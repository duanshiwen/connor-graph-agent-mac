#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit
import Darwin

// A separate local root. Never select a live journal or restore a transport grant.
extension EntityLedger {
    var dueSummary:String {
        dues.keys.sorted().compactMap { id -> String? in
            guard let row=dues[id] else { return nil }
            let f=row.fields
            let status=row.suspended ? "暂停关联，请复核" : ["open":"待付","skip":"已跳过","delay":"延期待付","paid":"已付"][f[4]]!
            let ref=f.count==7 ? "\n流水 "+f[5]+" · 版本 "+f[6] : ""
            return "\(f[0]) · \(f[1]) · 锚点 \(f[2]) · \(row.date) · \(row.amount) · \(status)"+ref
        }.joined(separator:"\n")
    }
}

actor WritableBranches {
    private struct Entry: Codable {
        let id: String
        let source, proof: Data
        let documents: [String]
        let frozen: FrozenEntityEvidence?
        var retirements:[[String]]? = nil
    }
    private struct Head: Codable {
        let current: Entry
        let previous: Entry?
        let older: [Entry]?

        var history: [Entry] { [previous].compactMap { $0 } + (older ?? []) }
    }
    struct Preview: Sendable {
        let token: String
        let summary: BackupSummary
        let rollback: Bool
        let destination: String
        let projectionDetail: String
    }
    private let session: FinanceSession
    private let root: URL
    private let key: SymmetricKey
    private let book: String
    private let binding: Data
    private struct PointerCheck: Codable {
        let current: Data
        let pending: Data?

        static func digest(_ raw: Data?) -> Data {
            Data(SHA256.hash(data:raw ?? Data()))
        }

        static func read(_ url: URL) throws -> Data? {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
                guard attrs[.type] as? FileAttributeType == .typeRegular else { throw FinanceError.corrupt }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
            return try Data(contentsOf:url)
        }

        static func load(_ root:URL, _ key:SymmetricKey) throws -> Self? {
            guard let raw = try read(root.appendingPathComponent("head-check")) else { return nil }
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined:raw),using:key,
                                        authenticating:Data("branch.head-check.v1".utf8))
            return try JSONDecoder().decode(Self.self,from:data)
        }

        func write(_ root:URL, _ key:SymmetricKey) throws {
            let box = try AES.GCM.seal(JSONEncoder().encode(self),using:key,
                                       authenticating:Data("branch.head-check.v1".utf8))
            guard let raw=box.combined else { throw FinanceError.corrupt }
            try raw.write(to:root.appendingPathComponent("head-check"), options:.atomic)
        }

        static func recover(_ raw:Data?, _ root:URL, _ key:SymmetricKey, fd:Int32) throws {
            let previous = Darwin.lseek(fd,0,SEEK_END)
            guard previous == 0 || previous == 1 else { throw FinanceError.corrupt }
            let value = digest(raw)
            if let saved = try load(root,key) {
                guard saved.current == value || saved.pending == value else { throw FinanceError.stale }
                if saved.pending != nil { try Self(current:value,pending:nil).write(root,key) }
            } else {
                guard previous == 0 else { throw FinanceError.corrupt }
                try Self(current:value,pending:nil).write(root,key)
            }
            if previous == 0, Darwin.ftruncate(fd,1) != 0 { throw FinanceError.corrupt }
        }
    }

    private func verifyHead() throws {
        do {
            guard let saved = try PointerCheck.load(root,key), saved.pending == nil,
                  saved.current == PointerCheck.digest(stamp),
                  try PointerCheck.read(root.appendingPathComponent("head")) == stamp else { throw FinanceError.stale }
        } catch {
            active?.session.revoke()
            throw error
        }
    }

    // The exclusive lease covers all three atomic writes. On interruption only the two
    // adjacent snapshots are eligible for recovery, never an arbitrary older head.
    private func publish(_ raw:Data, to pointer:URL, afterWrite: () throws -> Void = {}) throws {
        try verifyHead()
        let old = PointerCheck.digest(stamp), next = PointerCheck.digest(raw)
        try PointerCheck(current:old,pending:next).write(root,key)
        do {
            guard try PointerCheck.read(pointer) == stamp else { throw FinanceError.stale }
            try raw.write(to:pointer,options:.atomic)
            try afterWrite()
            try PointerCheck(current:next,pending:nil).write(root,key)
        } catch {
            active?.session.revoke()
            throw error
        }
    }

    private var lease: Int32 = -1
    private var active: FinanceService?
    private var head: Head?
    private var stamp: Data?
    private var authorizationGeneration=UUID()
    func questionGeneration() throws -> UUID {
        try check()
        guard let stamp,try Data(contentsOf:root.appendingPathComponent("head"))==stamp else { throw FinanceError.stale }
        return authorizationGeneration
    }
    private var busy = false
    struct LocalPreview: Sendable {
        let token: String
        let detail: String
    }
    private var localDraft: (proof:(String,EntityProof)?, preview: LocalPreview, next: Entry, prior: Data, expires: ContinuousClock.Instant)?
    private var draft: (preview: Preview, next: Entry, prior: Data?, target: Data, expires: ContinuousClock.Instant)?

    private let offlineHistory: Bool

    func openPrior(_ epoch:String,consent:Bool) throws -> WritableBranches {
        try check()
        guard consent,!offlineHistory else { throw FinanceError.denied }
        let limited=try session.historySession(epoch:epoch)
        let location=root.appendingPathComponent("offline-prior-"+epoch,isDirectory:true)
        return try WritableBranches(session:limited,root:location,master:key,book:book,offlineHistory:true)
    }

    init(session: FinanceSession, root: URL, master: SymmetricKey, book: String,offlineHistory:Bool=false) throws {
        self.offlineHistory=offlineHistory
        try session.authorized(writing: true) {}
        guard master.bitCount == 256 else { throw FinanceError.denied }
        self.session = session
        self.root = root
        self.book = book
        binding = try JSONEncoder().encode(["isolated.writable.v1", session.scope.owner, session.scope.epoch, session.scope.device, book])
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: session.storageBinding, info: binding, outputByteCount: 32)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw FinanceError.denied }
        let fd = Darwin.open(root.appendingPathComponent("lease").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FinanceError.denied }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw FinanceError.denied }
        do {
            let pointer = root.appendingPathComponent("head")
            if let raw = try PointerCheck.read(pointer) {
                let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: key, authenticating: binding)
                head = try JSONDecoder().decode(Head.self, from: bytes)
                stamp = raw
            }
            try PointerCheck.recover(stamp,root,key,fd:fd)
            lease = fd
        } catch { Darwin.close(fd); throw error }
    }

    deinit { active?.session.revoke(); if lease >= 0 { Darwin.close(lease) } }

    func close() throws {
        guard !busy, lease >= 0 else { throw FinanceError.stale }
        active?.session.revoke()
        active = nil
        localDraft = nil
        draft = nil
        Darwin.close(lease)
        lease = -1
    }

    private func check() throws {
        try session.authorized(writing: true) {}
        guard !busy, lease >= 0 else { throw FinanceError.stale }
        try verifyHead()
        if let entry=head?.current,let rows=entry.retirements,!rows.isEmpty {
            let registry=try OriginalRetirement.Store(scope:session.scope,book:book,source:SymmetricKey(data:entry.source))
            let markers=try rows.map {try OriginalRetirement.decode(JSONEncoder().encode($0))}
            let known=try registry.read().markers
            if markers.contains(where:{!known.contains($0)}) {
                try registry.update {state in for marker in markers {try state.add(marker)}}
            }
        }
    }

    private func folder(_ entry: Entry) throws -> URL {
        guard UUID(uuidString: entry.id)?.uuidString.lowercased() == entry.id else { throw FinanceError.corrupt }
        return root.appendingPathComponent(entry.id)
    }

    private func localKey(_ entry: Entry) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: binding, info: Data(entry.id.utf8), outputByteCount: 32)
    }

    private func service(_ entry: Entry) throws -> FinanceService {
        let dir = try folder(entry)
        let file = dir.appendingPathComponent("journal")
        for url in [dir, file] {
            guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw FinanceError.corrupt }
        }
        let raw = try Data(contentsOf: file)
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: localKey(entry), authenticating: session.storageBinding)
        var journal = try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
        let retired=try (entry.retirements ?? []).map {try OriginalRetirement.decode(JSONEncoder().encode($0))}
        journal.retiredOriginalIDs=Set(retired.map(\.blob)).union(journal.retiredOriginalIDs ?? [])
        guard journal.bookID == book, entry.source.count == 32 else { throw FinanceError.denied }
        try entry.frozen?.verify(book, owner: session.scope.owner, epoch: session.scope.epoch)
        return FinanceService(isolated: journal, file: file, session: try session.bookSession(),
                              sourceKey: SymmetricKey(data: entry.source), testKey: localKey(entry), recoveredLocalOnly: true, frozen: entry.frozen)
    }

    func current() async throws -> FinanceService {
        try check()
        if let active {
            if (try? active.session.authorized {}) != nil { return active }
            self.active = nil
        }
        guard let entry = head?.current else { throw FinanceError.stale }
        busy = true
        defer { busy = false }
        let next = try service(entry)
        _ = try await next.verifyBranch(entry.documents)
        active = next
        return next
    }

    func auditPage(_ id:String, _ page:Int) async throws -> String {
        try check()
        guard let entry = head?.current, entry.frozen != nil else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let copy = try service(entry)
        defer { copy.session.revoke() }
        guard let view = try await copy.verifiedBranchSnapshot(entry.documents).view else { throw FinanceError.corrupt }
        let result = try view.auditPage(id,page)
        try session.authorized {}
        return result
    }

    func localSummary() async throws -> String {
        try check()
        guard let entry = head?.current, let audit = entry.frozen?.audit else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let copy = try service(entry)
        defer { copy.session.revoke() }
        guard let projection=try await copy.verifiedBranchSnapshot(entry.documents).view else { throw FinanceError.corrupt }
        let sources = try (projection.verifiedImports?.groups ?? []).flatMap { group -> [String] in
            let key = try SourceRevision.entity(group.source)
            return group.disputed.map { "\(key)=\($0.operation) · \($0.day) · \($0.amount) 分" }
        }
        if projection.conflicts.isEmpty && !sources.isEmpty && !projection.values.values.contains(where: { $0.kind == "preference" }) {
            try session.authorized {}
            return "仅复核，不入账。当前 \(audit.reviewed ?? 0) 分。\n"+sources.joined(separator:"\n")
        }
        if !projection.conflicts.isEmpty {
            var lines = ["仅在本机裁决，原始争议记录保留。"] + sources
            for id in projection.options.keys.sorted() {
                for op in projection.options[id]!.keys.sorted() {
                    let cell = projection.options[id]![op]!
                    lines.append("\(id)=\(op)\n\(cell.kind) · \(cell.value)")
                }
            }
            try session.authorized {}
            return lines.joined(separator: "\n")
        }
        let ledger = try EntityLedger(projection,isolatedSubtotal:true)
        if !ledger.excluded.isEmpty {
            let lines = ledger.excluded.keys.sorted().map { "\($0) · \(ledger.excluded[$0]!)" }
            try session.authorized {}
            return "超额退款整组暂不计入。请选择更正，输入退款编号和调低后的金额，填 0 撤销。\n"+lines.joined(separator:"\n")
        }
        let rows = ledger.ledger.transactions.suffix(50).map { tx in
            let lines = tx.entries.map { "\($0.account) \($0.amount)" }.joined(separator: " / ")
            return "\(tx.business_date) · \(tx.id) · \(lines)"
        }
        try session.authorized {}
        let maps = ledger.mappings.keys.sorted().map { "来源 \($0) → \(ledger.mappings[$0]!)" }
        let rules = ledger.rules.keys.sorted().map { "规则 \($0) → \(ledger.rules[$0]!)" }
        let names = ledger.names.keys.sorted().map { "\($0) · \(ledger.names[$0]!)" }
        let chart = (names + maps + rules).joined(separator: "\n")
        return "本机续记 \(audit.localChanges?.count ?? 0) 条。隔离费用 \(ledger.totals.expense) 最小单位。\n" +
            sources.joined(separator:"\n") + "\n" + chart + "\n" + rows.joined(separator: "\n") + "\n" + ledger.budgetSummary + "\n" + ledger.claimSummary + "\n" + ledger.dueSummary + "\n" + ledger.positionSummary + "\n" + ledger.watchSummary + "\n" + ledger.scenarioSummary + "\n" + ledger.savingSummary + "\n" + ledger.proofSummary
    }

    func localMonths(_ period: String) async throws -> [EntityStream.Month] {
        try check()
        guard let entry = head?.current, let audit = entry.frozen?.audit else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let copy = try service(entry)
        defer { copy.session.revoke() }
        guard let view=try await copy.verifiedBranchSnapshot(entry.documents).view else { throw FinanceError.corrupt }
        let result = try view.months(period, cuts: audit.monthCuts?[period] ?? [], book: book)
        try session.authorized {}
        return result
    }

    func prepareLocalMonth(_ period: String) async throws -> LocalPreview {
        try check()
        draft = nil
        localDraft = nil
        guard let entry = head?.current, let frozen = entry.frozen, var audit = frozen.audit else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let prior = try Self.digest(folder(entry))
        let copy = try service(entry)
        defer { copy.session.revoke() }
        let (summary,journal,verified)=try await copy.verifiedBranchSnapshot(entry.documents)
        guard let view=verified else { throw FinanceError.corrupt }
        let month = try view.month(period)
        var cuts = audit.monthCuts?[period] ?? []
        guard cuts.last != month.operations else { throw FinanceError.duplicate }
        cuts.append(month.operations)
        if audit.monthCuts == nil { audit.monthCuts = [:] }
        audit.monthCuts?[period] = cuts
        try audit.verify(journal)
        let updated = try FrozenEntityEvidence(book: book, packets: frozen.packets, receipts: frozen.receipts, audit: audit, dispatch:frozen.dispatch)
        try updated.verify(book, owner: session.scope.owner, epoch: session.scope.epoch)
        let next = Entry(id: entry.id, source: entry.source, proof: entry.proof,
                         documents: summary.originalIDs ?? entry.documents, frozen: updated)
        let detail = "\(period) · 第 \(cuts.count) 版 · 收入 \(month.totals.income) · 费用 \(month.totals.expense) · 结余 \(month.totals.surplus)（最小单位）。仅在本分支留存。"
        try session.authorized(writing: true) {}
        let result = LocalPreview(token: financeID(), detail: detail)
        localDraft = (nil, result, next, prior, .now.advanced(by: .seconds(300)))
        return result
    }

    func prepareLocal(_ input: EntityEntry) async throws -> LocalPreview {
        try await prepareLocalChange(input, fields: nil)
    }

    func prepareLocalNames(_ text:String) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,names:text)
    }

    func prepareLocalBudgets(_ text:String) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,plans:text)
    }

    func prepareLocalBudget(_ fields: [String],cancel:String = "") async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(original:cancel), fields: fields)
    }

    struct DecisionList:Sendable {
        let token:String
        let view:EntityStream
    }
    private var decisionStamp:(token:String,stamp:Data?,prior:Data,expires:ContinuousClock.Instant)?

    func decisionList() async throws -> DecisionList {
        try check()
        decisionStamp=nil
        localDraft=nil
        guard let entry=head?.current,entry.frozen != nil else { throw FinanceError.denied }
        busy=true
        defer { busy=false }
        let prior=try Self.digest(folder(entry))
        let copy=try service(entry)
        defer { copy.session.revoke() }
        guard let view=try await copy.verifiedBranchSnapshot(entry.documents).view,
              try Self.digest(folder(entry))==prior,
              try Data(contentsOf:root.appendingPathComponent("head"))==stamp else { throw FinanceError.stale }
        try session.authorized {}
        let result=DecisionList(token:financeID(),view:view)
        decisionStamp=(result.token,stamp,prior,.now.advanced(by:.seconds(300)))
        return result
    }

    func prepareLocalDecision(_ selection:[String:String],displayed:DecisionList) async throws -> LocalPreview {
        try consumeList(displayed)
        return try await prepareLocalChange(EntityEntry(),fields:nil,selection:selection,displayed:displayed)
    }

    func prepareLocalCorrections(_ updates:[EntityEntry],displayed:DecisionList) async throws -> LocalPreview {
        try consumeList(displayed)
        return try await prepareLocalChange(EntityEntry(),fields:nil,displayed:displayed,updates:updates)
    }

    private func consumeList(_ displayed:DecisionList) throws {
        try check()
        guard let listed=decisionStamp,listed.token==displayed.token else { throw FinanceError.stale }
        decisionStamp=nil
        guard let entry=head?.current,listed.stamp==stamp,listed.expires>ContinuousClock.now,
              try Self.digest(folder(entry))==listed.prior else { throw FinanceError.stale }
    }

    func prepareLocalDecision(_ selection: [String:String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(), fields: nil, selection: selection)
    }

    func prepareLocalSource(_ id:String, selected:String) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,source:(id,selected))
    }

    func verifyLocalProof(_ id:String,document:String) async throws {
        try check()
        guard let entry=head?.current,entry.frozen?.audit != nil else { throw FinanceError.denied }
        busy=true
        defer { busy=false }
        let copy=try service(entry)
        defer { copy.session.revoke() }
        guard let verified=try await copy.verifiedBranchSnapshot(entry.documents).view else { throw FinanceError.corrupt }
        let ledger=try EntityLedger(verified)
        let bytes=try await copy.readOriginal(document)
        try checkAfterRead(ledger.proofs[id]?.matches(bytes)==true)
    }

    private func checkAfterRead(_ matches:Bool) throws {
        try session.authorized {}
        guard matches,try Data(contentsOf:root.appendingPathComponent("head"))==stamp else { throw FinanceError.stale }
    }

    func prepareLocalProof(_ target:String,document:String?) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,attachment:(target,document))
    }

    func prepareLocalRepayment(_ fields:[String],correcting:Bool=false) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,repayment:(fields,correcting))
    }
    func prepareLocalSaving(_ fields:[String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,saving:fields)
    }

    func prepareLocalWatch(_ fields:[String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,watch:fields)
    }

    func prepareLocalScenario(_ fields:[String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,scenario:fields)
    }

    func prepareLocalPosition(_ fields:[String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,position:fields)
    }

    func prepareLocalDue(_ fields:[String]) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,due:fields)
    }

    func prepareLocalClaim(_ id:String,payments:[String]?) async throws -> LocalPreview {
        try await prepareLocalChange(EntityEntry(),fields:nil,claim:(id,payments))
    }

    func prepareLocalRefund(_ input: EntityEntry) async throws -> LocalPreview {
        try await prepareLocalChange(input,fields:nil,repair:true)
    }

    private func prepareLocalChange(_ input: EntityEntry, fields: [String]?, plans:String?=nil, names:String?=nil, selection: [String:String]? = nil, displayed:DecisionList? = nil, repair: Bool = false, source:(String,String)? = nil,claim:(String,[String]?)? = nil,due:[String]? = nil,watch:[String]? = nil,scenario:[String]? = nil,position:[String]? = nil,saving:[String]? = nil,repayment:([String],Bool)? = nil,attachment:(String,String?)? = nil,updates:[EntityEntry]? = nil) async throws -> LocalPreview {
        try check()
        draft = nil
        localDraft = nil
        guard let entry = head?.current, let frozen = entry.frozen, var audit = frozen.audit,
              input.kind != .setup else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let prior = try Self.digest(folder(entry))
        let copy = try service(entry)
        defer { copy.session.revoke() }
        let (summary,journal,verified)=try await copy.verifiedBranchSnapshot(entry.documents)
        guard let before=verified else { throw FinanceError.corrupt }
        if let displayed,displayed.view != before { throw FinanceError.stale }
        let edit: EntityStream.Edit
        if let updates {
            edit=try EntityEntry.amendTogether(updates,in:before,journal:journal)
        } else if let (target,document)=attachment {
            var bytes:Data?
            if let document { bytes=try await copy.readOriginal(document) }
            edit=try EntityProof.change(before,target,bytes:bytes)
        } else if let repayment { edit=try EntityEntry.repayment(before,repayment.0,correcting:repayment.1) }
        else if let saving { edit=try EntitySaving.preview(before,saving) }
        else if let watch { edit=try EntityWatch.revise(before,watch) }
        else if let scenario { edit=try EntityScenario.revise(before,scenario) }
        else if let position { edit=try EntityPosition.preview(before,position) }
        else if let due { edit=try EntityDue.revise(before,due) }
        else if let (id,payments) = claim {
            edit = try EntityLedger.link(before,advance:id,repayments:payments)
        } else if let (id,selected) = source {
            guard let group = try before.verifiedImports?.groups.first(where:{ try SourceRevision.entity($0.source) == id }),
                  !group.disputed.isEmpty else { throw FinanceError.stale }
            let heads = before.heads[id] ?? []
            let rows = group.disputed.map { [$0.operation,$0.transaction,$0.day,$0.expense,$0.funding,String($0.amount)] }
            let value = try PostingDigests.entityCanonical(JSONSerialization.data(withJSONObject:[group.source,rows,selected] as [Any]))
            edit = EntityStream.Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
                kind:heads.count > 1 ? "entity.resolve" : "entity.write",affected_ids:[id],parents:heads,dependencies:[],
                body:.init(changes:[[id,"source",heads.joined(separator:","),value]]))
        } else if repair {
            guard let parent = before.values[input.original]?.operation else { throw FinanceError.invalid }
            edit = try EntityLedger.correct(before, book:book, id:input.original, parent:parent, minor:input.minor)
        } else if let selection { edit = try before.combine(selection, book: book) }
        else if let names { edit=try EntityEntry.rename(before,book:journal.bookID,text:names) }
        else if let plans { edit=try EntityEntry.reviseBudgets(before,book:journal.bookID,plans:EntityEntry.plans(plans)) }
        else if let fields { edit = try EntityEntry.revisedBudget(before,journal:journal,fields:fields,cancel:input.original) }
        else { edit = try input.edit(before, journal: journal) }
        guard before.waiting.isEmpty, before.conflicts.isEmpty || edit.kind=="entity.resolve" else { throw FinanceError.stale }
        try before.requireReviewedChoice(edit)
        var changes = audit.localChanges ?? []
        changes.append(try JSONEncoder().encode(edit))
        audit.localChanges = changes
        if edit.body.changes.contains(where: { $0[1] == "source" }) {
            let inputs = try audit.inputs.filter { item in
                let json = try JSONSerialization.jsonObject(with:item.body) as? [String:Any]
                return (json?["kind"] as? String)?.hasPrefix("entity.") == true
            }.map { $0.body }
            let revised = try EntityStream.replay(inputs + changes,book:book)
            let amount = try before.verifiedImports?.reviewedTotal(revised)
            audit = .init(inputs:audit.inputs,reviewed:amount,localChanges:changes,monthCuts:audit.monthCuts)
        }
        let projection = try audit.projection(journal)
        let updated = try FrozenEntityEvidence(book: book, packets: frozen.packets, receipts: frozen.receipts, audit: audit, dispatch:frozen.dispatch)
        try updated.verify(book, owner: session.scope.owner, epoch: session.scope.epoch)
        let next = Entry(id: entry.id, source: entry.source, proof: entry.proof,
                         documents: summary.originalIDs ?? entry.documents, frozen: updated)
        var detail = edit.body.changes.map { row in
            let previous = before.values[row[0]]?.value ?? "无有效值"
            return "\(row[0]) · \(previous) → \(row[3])"
        }.joined(separator: "\n")
        detail += "\n争议 \(before.conflicts.count) → \(projection.conflicts.count)。仅在独立副本保存，不会发送。"
        if let (id,selected) = source {
            detail = "仅在副本复核 \(id) · \(selected.isEmpty ? "撤回" : selected)，复核额 \(frozen.audit?.reviewed ?? 0) → \(audit.reviewed ?? 0) 分。不入账、不发送。"
        } else if projection.conflicts.isEmpty && projection.values.values.allSatisfy({ $0.kind == "source" }) {
            guard let amount = audit.reviewed else { throw FinanceError.invalid }
            detail += "\n仅来源复核 \(amount) 分，不入账。"
        } else if projection.conflicts.isEmpty {
            let after = try EntityLedger(projection,isolatedSubtotal:repair || selection != nil)
            guard after.ledger.currency == journal.ledger.currency else { throw FinanceError.invalid }
            detail += "\n\(after.ledger.currency.rawValue) 最小单位，收入 \(after.totals.income)，费用 \(after.totals.expense)。"
            if !before.conflicts.isEmpty && !after.claimSummary.isEmpty { detail += "\n请核对应收候选及失效关联。" }
            if claim != nil { detail += "\n原应收\n" + (try EntityLedger(before)).claimSummary }
            if !after.proofs.isEmpty { detail += "\n凭证关联\n"+after.proofSummary }
            if !after.savings.isEmpty {
                if let old=try? EntityLedger(before) { detail += "\n原分配\n"+old.savingSummary }
                detail += "\n新分配\n"+after.savingSummary
            }
            if !after.positions.isEmpty {
                if let old=try? EntityLedger(before) { detail += "\n原持仓\n"+old.positionSummary }
                detail += "\n新持仓\n"+after.positionSummary
            }
            if !after.dues.isEmpty {
                if let old=try? EntityLedger(before) { detail += "\n原订阅\n"+old.dueSummary }
                detail += "\n新订阅\n"+after.dueSummary
            }
            if !after.claimSummary.isEmpty { detail += "\n新应收\n" + after.claimSummary }
            if !after.excluded.isEmpty {
                for key in after.excluded.keys.sorted() { detail += "\n\(key) · 排除 \(after.excluded[key] ?? 0)" }
                detail += "\n仍有 \(after.excluded.count) 笔超额退款未计入，以上仅为小计。"
            } else if !after.budgets.isEmpty {
                if !repair && before.conflicts.isEmpty { detail += "\n原各期\n" + (try EntityLedger(before)).budgetSummary }
                detail += "\n变更后各期\n" + after.budgetSummary
            }
        }
        try session.authorized(writing: true) {}
        let result = LocalPreview(token: financeID(), detail: detail)
        var binding:(String,EntityProof)?
        if let document=attachment?.1 {
            guard let link=try EntityLedger(projection).proofs[edit.affected_ids[0]] else { throw FinanceError.stale }
            binding=(document,link)
        }
        localDraft = (binding, result, next, prior, .now.advanced(by: .seconds(300)))
        return result
    }

    func cancelLocal(_ token: String) {
        if localDraft?.preview.token == token { localDraft = nil }
    }

    func confirmLocal(_ token: String) async throws {
        try check()
        guard let pending = localDraft, pending.preview.token == token, pending.next.id == head?.current.id
        else { throw FinanceError.stale }
        localDraft = nil
        busy = true
        defer { busy = false }
        let next = try service(pending.next)
        _ = try await next.verifyBranch(pending.next.documents)
        if let (document,link)=pending.proof {
            let bytes=try await next.readOriginal(document)
            guard link.matches(bytes) else { throw FinanceError.stale }
        }
        let update = Head(current: pending.next, previous: head?.previous, older: head?.older)
        let encrypted = try AES.GCM.seal(JSONEncoder().encode(update), using: key, authenticating: binding)
        guard let raw = encrypted.combined else { throw FinanceError.corrupt }
        let pointer = root.appendingPathComponent("head")
        try FinanceService.publishBranch(session) {
            guard try Data(contentsOf: pointer) == stamp, try Self.digest(folder(pending.next)) == pending.prior,
                  !Task.isCancelled, ContinuousClock.now < pending.expires else { throw FinanceError.stale }
            try publish(raw,to:pointer)
            active?.session.revoke()
            active = next
            stamp = raw
            authorizationGeneration=UUID()
            head = update
        }
    }

    private func proof(_ id: String, _ material: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(material.utf8), using:
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: Data(id.utf8), info: Data("rollback".utf8), outputByteCount: 32)))
    }

    func compareDeliveries(source:FinanceService,access:ImportSendAccess) async throws -> String {
        try check()
        guard !offlineHistory,source.session === session,let entry=head?.current,let frozen=entry.frozen else { throw FinanceError.denied }
        busy=true
        defer { busy=false }
        let copy=try service(entry)
        defer { copy.session.revoke() }
        _=try await copy.verifyBranch(entry.documents)
        let result=try await source.compareDeliveries(frozen,access:access)
        try checkAfterRead(head?.current.id==entry.id)
        try access.check(session,book:book)
        return result
    }

    func exportGraphs(material:String,includeFrozen:Bool=false) async throws -> Data {
        try check()
        guard !offlineHistory || includeFrozen,let entry=head?.current,let evidence=entry.frozen,let audit=evidence.audit,
              (includeFrozen ? !evidence.packets.isEmpty : evidence.packets.isEmpty && evidence.receipts==nil) else { throw FinanceError.denied }
        busy=true
        defer { busy=false }
        let copy=try service(entry)
        defer { copy.session.revoke() }
        _=try await copy.verifyBranch(entry.documents)

        let codec=EntityArchive(owner:session.scope.owner,epoch:session.scope.epoch,book:book)
        let history=try audit.portableHistory()
        let data=try includeFrozen ? codec.sealFrozen(.init(history:history,packets:evidence.packets,receipts:evidence.receipts),material:material) : codec.seal(history,material:material)
        try session.authorized(writing:true) {}
        return data
    }

    func prepareGraphs(_ archives:[Data],material:String,template:Journal,includeFrozen:Bool=false) async throws -> Preview {
        try check()
        draft=nil
        localDraft=nil
        guard !offlineHistory || includeFrozen,template.bookID==book,(1...32).contains(archives.count),
              archives.reduce(0,{ $0+$1.count })<=64<<20 else { throw FinanceError.invalid }
        let codec=EntityArchive(owner:session.scope.owner,epoch:session.scope.epoch,book:book)
        guard !includeFrozen || archives.count==1 else { throw FinanceError.invalid }
        let frozenInput = try includeFrozen ? codec.readFrozen(archives[0],material:material) : nil
        let history=try frozenInput?.history ?? codec.reconcileHistory(archives,material:material)
        let empty=Journal(currency:template.ledger.currency,timezone:template.ledger.timezone,
                          accounts:["bank":.asset,"food":.expense,"salary":.income],liquid:["bank"],bookID:book)
        let graph=try history.audit(empty)
        _ = try graph.projection(empty)
        let frozen=try FrozenEntityEvidence(book:book,packets:frozenInput?.packets ?? [],receipts:frozenInput?.receipts,audit:graph)
        // New deduplication key for the empty local journal only. Never import a source grant.
        let backup=try AppleBackup(scope:session.scope,journal:empty,sourceKey:SymmetricKey(size:.bits256),frozen:frozen)
        let inner=try BackupContainer.seal(JSONEncoder().encode(backup),material:material)
        let bundle=try OriginalBundle.encode(archive:inner,ids:[]) { _ in throw FinanceError.invalid }
        return try await prepareBundle(BackupContainer.seal(bundle,material:material),material:material)
    }

    func prepare(_ archive: Data, material: String) async throws -> Preview {
        guard !offlineHistory else { throw FinanceError.denied }
        return try await prepareBundle(archive,material:material)
    }

    func prepareJoint(_ ordinary:Data,material:String,history:Data,historyMaterial:String) async throws -> Preview {
        try check()
        draft=nil
        localDraft=nil
        guard !offlineHistory,history.count<=64<<20 else { throw FinanceError.denied }
        return try await prepareBundle(ordinary,material:material,joining:(history,historyMaterial))
    }

    private func prepareBundle(_ archive:Data,material:String,joining:(Data,String)?=nil) async throws -> Preview {
        try check()
        localDraft = nil
        busy = true
        draft = nil
        defer { busy = false }
        let prior = try head.map { try Self.digest(folder($0.current)) }
        let outer=try BackupContainer.open(archive,material:material)
        let payload:Data
        var documents:[String:Data]
        if outer.starts(with:OriginalBundle.magic) {
            let bundle=try OriginalBundle.decode(outer)
            guard !archive.dropFirst(8).prefix(12).elementsEqual(bundle.archive[8..<20]) else { throw FinanceError.corrupt }
            payload=try BackupContainer.open(bundle.archive,material:material)
            documents=bundle.documents
        } else {
            payload=outer
            documents=[:]
        }
        let backup=try JSONDecoder().decode(AppleBackup.self,from:payload)
        let summary = try backup.inspect(scope: session.scope)
        if let source=backup.branchSource {
            let registry=try OriginalRetirement.Store(scope:session.scope,book:book,source:SymmetricKey(data:source))
            var projected=try registry.read()
            for row in backup.original_retirements ?? [] {try projected.add(OriginalRetirement.decode(JSONEncoder().encode(row)))}
            let retired=Set(projected.markers.map(\.blob))
            documents=documents.filter{!retired.contains($0.key)}
        }
        try backup.journal.verifyFillDocuments(documents)
        guard let source = backup.branchSource, !summary.olderEpoch, !summary.missingMappings,
              backup.journal.bookID == book else { throw FinanceError.denied }
        var evidence=backup.frozen
        if let (bytes,secret)=joining {
            guard evidence==nil,outer.starts(with:OriginalBundle.magic) else { throw FinanceError.denied }
            let codec=EntityArchive(owner:session.scope.owner,epoch:session.scope.epoch,book:book)
            let input=try codec.readFrozen(bytes,material:secret)
            let audit=try input.history.audit(backup.journal)
            _=try audit.projection(backup.journal)
            evidence=try FrozenEntityEvidence(book:book,packets:input.packets,receipts:input.receipts,audit:audit)
            try evidence?.verify(book,owner:session.scope.owner,epoch:session.scope.epoch)
        }
        let id = financeID()
        let entry = Entry(id: id, source: source, proof: proof(id, material), documents: documents.keys.sorted(), frozen: evidence, retirements:backup.original_retirements)
        let dir = try folder(entry)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let box = try AES.GCM.seal(JSONEncoder().encode(backup.journal), using: localKey(entry), authenticating: session.storageBinding)
        guard let raw = box.combined else { throw FinanceError.corrupt }
        try raw.write(to: dir.appendingPathComponent("journal"), options: .withoutOverwriting)
        let next = try service(entry)
        defer { next.session.revoke() }
        try await next.installBranch(documents)
        return try await stage(next, entry, prior, false)
    }

    func historyIDs() throws -> [String] {
        try check()
        guard let head else { return [] }
        guard try Data(contentsOf: root.appendingPathComponent("head")) == stamp else { throw FinanceError.stale }
        let ids = head.history.map { $0.id }
        guard !ids.contains(head.current.id), Set(ids).count == ids.count else { throw FinanceError.corrupt }
        return ids
    }

    func prepareRollback(material: String, destination: String? = nil) async throws -> Preview {
        try check()
        localDraft = nil
        draft = nil
        let ids = try historyIDs()
        guard let head, let target = destination ?? ids.first, let index = ids.firstIndex(of: target)
        else { throw FinanceError.denied }
        let entry = head.history[index]
        guard entry.proof == proof(entry.id, material) else { throw FinanceError.denied }
        busy = true
        defer { busy = false }
        let next = try service(entry)
        defer { next.session.revoke() }
        return try await stage(next, entry, Self.digest(folder(head.current)), true)
    }

    private func stage(_ next: FinanceService, _ entry: Entry, _ prior: Data?, _ rollback: Bool) async throws -> Preview {
        func describe(_ view: EntityStream?) -> String {
            guard let view else { return "无共享复核记录" }
            guard view.waiting.isEmpty, view.conflicts.isEmpty, let ledger = try? EntityLedger(view)
            else { return "暂不能完整核算，等待 \(view.waiting.count) 项，冲突 \(view.conflicts.count) 项" }
            return "\(ledger.ledger.currency.rawValue) 最小单位 · 净资产 \(ledger.totals.knownAssets) · 欠款 \(ledger.totals.debt) · 费用 \(ledger.totals.expense)"
        }
        let snapshot = try await next.verifiedBranchSnapshot(entry.documents)
        var detail = "目标分支 · " + describe(snapshot.view)
        if let previous = head?.current {
            let current = try service(previous)
            defer { current.session.revoke() }
            let source = try await current.verifiedBranchSnapshot(previous.documents)
            detail = "当前分支 · " + describe(source.view) + "\n" + detail
        }
        try session.authorized(writing:true) {}
        let preview = Preview(token: financeID(), summary: snapshot.summary, rollback: rollback,
                              destination: entry.id, projectionDetail: detail)
        draft = (preview, entry, prior, try Self.digest(folder(entry)), .now.advanced(by: .seconds(300)))
        return preview
    }

    private static func digest(_ dir: URL) throws -> Data {
        let attrs = try dir.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard attrs.isSymbolicLink != true else { throw FinanceError.corrupt }
        if attrs.isRegularFile == true { return Data(SHA256.hash(data: try Data(contentsOf: dir))) }
        guard attrs.isDirectory == true else { throw FinanceError.corrupt }
        var rows = [[Data]]()
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() {
            rows.append([Data(name.utf8), try digest(dir.appendingPathComponent(name))])
        }
        return Data(SHA256.hash(data: try JSONEncoder().encode(rows)))
    }

    func confirm(_ token: String, beforePublish: @Sendable () throws -> Void = {}) async throws {
        try await confirmSwitch(token, beforePublish:beforePublish, afterWrite:{})
    }

    func confirmSwitch(_ token: String, beforePublish: @Sendable () throws -> Void, afterWrite: @Sendable () throws -> Void) async throws {
        try check()
        guard let draft, draft.preview.token == token else { throw FinanceError.stale }
        self.draft = nil
        busy = true
        defer { busy = false }
        let next = try service(draft.next)
        guard try await next.verifyBranch(draft.next.documents) == draft.preview.summary else { throw FinanceError.corrupt }
        var prior = head?.current
        if let previous = prior {
            let check = try service(previous)
            defer { check.session.revoke() }
            let summary = try await check.verifyBranch(previous.documents)
            prior = Entry(id: previous.id, source: previous.source, proof: previous.proof,
                          documents: summary.originalIDs ?? previous.documents, frozen: previous.frozen,retirements:previous.retirements)
        }
        let older = head?.history.filter { $0.id != draft.next.id }
        let updated = Head(current: draft.next, previous: prior, older: older)
        let box = try AES.GCM.seal(JSONEncoder().encode(updated), using: key, authenticating: binding)
        guard let raw = box.combined else { throw FinanceError.corrupt }
        let pointer = root.appendingPathComponent("head")
        try beforePublish()
        try FinanceService.publishBranch(session) {
            let actual = FileManager.default.fileExists(atPath: pointer.path) ? try Data(contentsOf: pointer) : nil
            guard actual == stamp, try head.map({ try Self.digest(folder($0.current)) }) == draft.prior,
                  try Self.digest(folder(draft.next)) == draft.target,
                  !Task.isCancelled, ContinuousClock.now < draft.expires else { throw FinanceError.stale }
            try publish(raw,to:pointer,afterWrite:afterWrite)
            active?.session.revoke()
            active = next
            stamp = raw
            authorizationGeneration=UUID()
            head = updated
        }
        // Tombstones from a selected backup become durable only after explicit
        // activation, never while preparing or cancelling its preview.
        let registry=try OriginalRetirement.Store(scope:session.scope,book:book,source:SymmetricKey(data:draft.next.source))
        try registry.update {state in
            for row in draft.next.retirements ?? [] {try state.add(OriginalRetirement.decode(JSONEncoder().encode(row)))}
        }
    }
}
#endif
