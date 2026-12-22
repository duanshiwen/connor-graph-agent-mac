#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

struct WritableBranchPage: View {
    let service: FinanceService
    let branches: WritableBranches
    let access: ImportSendAccess?
    @State private var key = ""
    @State private var preview: WritableBranches.Preview?
    @State private var message = ""
    @State private var picking = false
    @State private var pickingGraphs = false
    @State private var jointHistory:Data?
    @State private var historyMaterial=""
    @State private var pickingHistory=false
    @State private var jointMode=false
    @State private var frozenMode = false
    @State private var generated = ""
    @State private var expires = ContinuousClock.now
    @State private var saving = false
    @State private var archive: EncryptedJournalFile?
    @Environment(\.scenePhase) private var scene
    @State private var copies = [String]()
    @State private var selectedCopy = ""
    @State private var history = [String]()
    @State private var openingPrior = false
    @State private var continuing = false
    @State private var busy = false
    @State private var child: FinanceViewModel?
    @State private var generation = 0

    private var jointControls:some View {
        Group {
            Button("第一步，选择冻结发送历史") {
                jointHistory=nil
                historyMaterial=""
                pickingHistory=true
            }.frame(minHeight:48)
            .fileImporter(isPresented:$pickingHistory,allowedContentTypes:[.data]) { result in
                guard let url=try? result.get() else { clear();return }
                perform {
                    let data=try await service.pickedBackupData(url)
                    guard data.count<=64<<20 else { throw FinanceError.invalid }
                    jointHistory=data
                }
            }
            if jointHistory != nil {
                Text("上方输入普通账恢复码，下方输入冻结历史恢复码。两账分别核算，原件只从普通备份恢复。")
                SecureField("冻结历史恢复码",text:$historyMaterial).frame(minHeight:48)
                Button("第二步，选择普通备份并联合核验") { jointMode=true; picking=true }
                    .disabled(key.isEmpty || historyMaterial.isEmpty).frame(minHeight:48)
                Button("取消联合核验") { clear() }.frame(minHeight:48)
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        let token = generation
        Task {
            defer { busy = false; key = "" }
            do {
                try await operation()
                if generation != token { clear() }
            } catch {
                clear()
                message = "请核对恢复码、同代备份、映射和原件完整性，重新预览。"
            }
        }
    }

    private func clear() {
        generation += 1
        jointHistory=nil
        historyMaterial=""
        jointMode=false
        generated = ""
        frozenMode = false
        saving = false
        archive = nil
        key = ""
        preview = nil
        message = ""
        copies = []
        selectedCopy = ""
        history = []
        child?.lock()
        child = nil
    }

    var body: some View {
        List {
            Text("仅恢复同代合成备份或共享历史。写入独立目录，保留当前账本，不继承同步权限。")
            if let preview {
                let summary = preview.summary
                if summary.dispatchCount>0 {
                    Text("只读发送历史 \(summary.dispatchCount) 件，\(summary.dispatchReceipts) 件带回执游标。")
                }
                Text("共享复核输入 \(summary.frozenInputCount) 条。")
                Text("待封装 \(summary.pendingCount) 项，冻结密文 \(summary.frozenCount) 条，其中待核对 \(summary.frozenAwaiting) 条、原设备已核验 \(summary.frozenVerified) 条。仅保留历史，不发送。")
                Text("操作 \(summary.operationCount) 项 · 有效流水 \(summary.postingCount) 笔 · 原件 \(summary.originalIDs?.count ?? 0) 件")
                Text("目标分支 " + preview.destination).privacySensitive()
                Text(preview.projectionDetail).privacySensitive()
                Button(preview.rollback ? "确认切回所选分支" : "确认切换到可写副本") {
                    perform {
                        try await branches.confirm(preview.token)
                        history = []
                        self.preview = nil
                        message = "已切换独立分支。"
                    }
                }.frame(minHeight: 48)
                Button("取消") { clear() }.frame(minHeight: 48)
            } else {
                SecureField("恢复码", text: $key).frame(minHeight: 48)
                if !generated.isEmpty {
                    Text(frozenMode ? "包含共享历史、冻结发送密文及原设备回执标记。无普通账、原件或发送权限。请单独保管新码，五分钟内重新输入。" : "仅导出当前共享分支的操作、导入复核证据及冻结月报。普通账、原件和待发状态不在包内。请单独保管新恢复码，五分钟内重新输入。")
                    Text(generated).textSelection(.enabled)
                    Button("确认导出共享历史") {
                        let expected = generated
                        let include = frozenMode
                        frozenMode = false
                        generated = ""
                        perform {
                            guard key == expected, ContinuousClock.now < expires else { throw FinanceError.denied }
                            let token = generation
                            let bytes = try await branches.exportGraphs(material:expected,includeFrozen:include)
                            guard generation == token, ContinuousClock.now < expires, scene == .active else { throw FinanceError.denied }
                            archive = EncryptedJournalFile(bytes)
                            saving = true
                        }
                    }.disabled(key.isEmpty).frame(minHeight:48)
                    Button("取消导出") { clear() }.frame(minHeight:48)
                } else {
                Button("为含冻结发送记录的分支生成专用导出码") {
                    clear()
                    frozenMode = true
                    generated = BackupContainer.newRecoveryMaterial()
                    expires = ContinuousClock.now.advanced(by:.seconds(300))
                }.frame(minHeight:48)
                Button("为当前共享历史分支生成新导出码") {
                    clear()
                    generated = BackupContainer.newRecoveryMaterial()
                    expires = ContinuousClock.now.advanced(by:.seconds(300))
                }.frame(minHeight:48)
                Button("读取本账的补件副本列表") {
                    perform { copies = try await service.readOnlyCopies() }
                }.frame(minHeight:48)
                if !copies.isEmpty {
                    Picker("补件副本",selection:$selectedCopy) {
                        Text("直接打开联合备份").tag("")
                        ForEach(copies,id:\.self) { Text($0).tag($0) }
                    }
                }
                if !selectedCopy.isEmpty { Text("请选择恢复目标最初使用的备份，不要选择供件方文件。只读副本不保存来源密钥。") }
                Button(selectedCopy.isEmpty ? "选择联合备份并预览" : "选择原目标备份并核验补件") { picking = true }.disabled(key.isEmpty).frame(minHeight: 48)
                if selectedCopy.isEmpty {
                    jointControls
                    Text("单独接手共享历史时，普通账为空并生成新的本机去重密钥，仅保留包内核验通过的月报和导入复核证据，无原件和来源密钥。")
                    Button("另行载入一份含冻结发送记录的共享历史") { frozenMode=true; pickingGraphs=true }
                        .disabled(key.isEmpty).frame(minHeight:48)
                    Button("选择同一恢复码的共享历史并预览合并") { frozenMode=false; pickingGraphs=true }
                        .disabled(key.isEmpty).frame(minHeight:48)
                        .fileImporter(isPresented:$pickingGraphs,allowedContentTypes:[.data],allowsMultipleSelection:true) { result in
                            let include = frozenMode
                            frozenMode = false
                            guard let urls=try? result.get(),(1...32).contains(urls.count),!include || urls.count==1 else { key=""; return }
                            perform {
                                var data=[Data](),total=0
                                for url in urls {
                                    let bytes=try await service.pickedBackupData(url)
                                    total+=bytes.count
                                    guard total<=64<<20 else { throw FinanceError.invalid }
                                    data.append(bytes)
                                }
                                let journal=try await service.snapshot()
                                preview=try await branches.prepareGraphs(data,material:key,template:journal,includeFrozen:include)
                            }
                        }
                }
                if let access {
                    Button("只读核对冻结发送历史与本机收件") {
                        message = ""
                        perform {
                            let result=try await branches.compareDeliveries(source:service,access:access)
                            guard scene == .active else { throw FinanceError.locked }
                            message=result
                        }
                    }.frame(minHeight: 48)
                }
                Button("单独恢复旧代离线历史") { clear();openingPrior=true }.frame(minHeight:48)
                Button("读取已激活的历史分支") {
                    perform { history = try await branches.historyIDs() }
                }.frame(minHeight: 48)
                ForEach(history, id: \.self) { id in
                    Button("核验并预览切回 " + id) {
                        perform { preview = try await branches.prepareRollback(material: key, destination: id) }
                    }.disabled(key.isEmpty).privacySensitive().frame(minHeight: 48)
                }
                Button("用前一分支的恢复码预览切回") {
                    perform { preview = try await branches.prepareRollback(material: key) }
                }.disabled(key.isEmpty).frame(minHeight: 48)
                Button("在独立流水区续记") { key = ""; continuing = true }.frame(minHeight: 48)
                Button("进入已选分支") {
                    perform {
                        let active = try await branches.current()
                        child = FinanceViewModel(service: active)
                    }
                }.frame(minHeight: 48)
            }
            }
            if !message.isEmpty { Text(message) }
        }
        .disabled(busy)
        .onChange(of: scene) { _, phase in if phase == .background { clear() } }
        .sheet(isPresented:$openingPrior) { PriorHistoryPage(service:service,live:branches) }
        .fileExporter(isPresented:$saving,document:archive,contentType:.data,defaultFilename:"ConnorHistory.cnfb") { result in
            guard archive != nil else { return }
            archive = nil
            message = (try? result.get()) == nil ? "未保存共享历史。" : "共享历史已保存，请分开保管恢复码。"
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            let joint=jointMode
            jointMode=false
            guard let url = try? result.get() else { clear(); return }
            perform {
                let data = try await service.pickedBackupData(url)
                if joint {
                    guard let frozen=jointHistory,selectedCopy.isEmpty else { throw FinanceError.denied }
                    defer { jointHistory=nil;historyMaterial="" }
                    preview=try await branches.prepareJoint(data,material:key,history:frozen,historyMaterial:historyMaterial)
                    return
                }
                let bundle = selectedCopy.isEmpty ? data : try await service.assembleStored(selectedCopy,original:data,material:key)
                preview = try await branches.prepare(bundle, material: key)
            }
        }
        .sheet(isPresented: $continuing) {
            BranchEntryPage(branches: branches).frame(minWidth: 300, minHeight: 360)
        }
        .sheet(isPresented: Binding(get: { child != nil }, set: { if !$0 { clear() } })) {
            if let child { FinanceWorkspace(model: child, selectedMail: nil).frame(minWidth: 300, minHeight: 360) }
        }
        .onDisappear { clear() }
        .privacySensitive()
    }
}

struct BranchEntryPage: View {
    let branches: WritableBranches
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var input = EntityEntry()
    @State private var paired=false
    @State private var partners=[EntityEntry(kind:.amend)]
    @State private var detail = ""
    @State private var issue = ""
    @State private var month = ""
    @State private var reports = [EntityStream.Month]()
    @State private var draft: WritableBranches.LocalPreview?
    @State private var busy = false
    @State private var generation = 0

    private func reset() {
        generation += 1
        if let draft { Task { await branches.cancelLocal(draft.token) } }
        input = EntityEntry()
        paired=false
        partners=[EntityEntry(kind:.amend)]
        reports = []
        month = ""
        caps = ""
        picks = ""
        available=nil
        selected.removeAll()
        percent = "80"
        carry = false
        voidExpense=""
        budgetScope = "*"
        draft = nil
        detail = ""
        issue = ""
    }

    private func monthAction(save: Bool) async {
        guard !busy, phase == .active else { return }
        let token = generation
        busy = true
        reports = []
        issue = ""
        defer { busy = false }
        do {
            if save {
                let result = try await branches.prepareLocalMonth(month)
                guard token == generation else { await branches.cancelLocal(result.token); return }
                draft = result
            } else {
                let result = try await branches.localMonths(month)
                guard token == generation else { return }
                reports = result
                if result.isEmpty { issue = "该月尚无留存版本。" }
            }
        } catch {
            if token == generation { issue = "请核对月份、解锁状态或是否已经留存本版。" }
        }
    }

    @State private var voidExpense=""
    @State private var budgetScope = "*"
    @State private var caps = ""
    @State private var picks = ""
    @State private var available:WritableBranches.DecisionList?
    @State private var selected=[String:String]()
    @State private var percent = "80"
    @State private var carry = false

    private func run(_ entry: EntityEntry? = nil, confirm: String? = nil, budget: [String]? = nil, plans:String?=nil, names:String?=nil, choose: Set<String>? = nil, repair: Bool = false, source:Bool = false,claim:(String,[String]?)? = nil,due:[String]? = nil,watch:[String]? = nil,scenario:[String]? = nil,position:[String]? = nil,saving:[String]? = nil,repayment:([String],Bool)? = nil,attachment:(String,String?,Bool)? = nil) async {
        guard !busy, phase == .active else { return }
        busy = true
        let current = generation
        defer { busy = false }
        do {
            if let confirm { try await branches.confirmLocal(confirm) }
            if let (id,document,verify)=attachment {
                if verify,let document {
                    try await branches.verifyLocalProof(id,document:document)
                    guard current==generation else { return }
                    issue="本次读取的原件与凭证、流水版本相符。"
                } else {
                    let next=try await branches.prepareLocalProof(id,document:document)
                    guard current==generation else { await branches.cancelLocal(next.token); return }
                    draft=next
                    issue=""
                }
            } else if let repayment {
                let next=try await branches.prepareLocalRepayment(repayment.0,correcting:repayment.1)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let saving {
                let next=try await branches.prepareLocalSaving(saving)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let watch {
                let next=try await branches.prepareLocalWatch(watch)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let scenario {
                let next=try await branches.prepareLocalScenario(scenario)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let position {
                let next=try await branches.prepareLocalPosition(position)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let due {
                let next=try await branches.prepareLocalDue(due)
                guard current==generation else { await branches.cancelLocal(next.token); return }
                draft=next
                issue=""
            } else if let (id,payments) = claim {
                let next = try await branches.prepareLocalClaim(id,payments:payments)
                guard current == generation else { await branches.cancelLocal(next.token); return }
                draft = next
                issue = ""
            } else if source {
                let pair = picks.components(separatedBy:"=")
                guard pair.count == 2, !pair[1].isEmpty else { throw FinanceError.invalid }
                let next = try await branches.prepareLocalSource(pair[0],selected:pair[1] == "0" ? "" : pair[1])
                guard current == generation else { await branches.cancelLocal(next.token); return }
                picks = ""
                draft = next
                issue = ""
            } else if let choose,let available {
                let values=selected.filter { choose.contains($0.key) }
                let next=try await branches.prepareLocalDecision(values,displayed:available)
                guard current == generation else { await branches.cancelLocal(next.token); return }
                picks = ""
                draft = next
                issue = ""
            } else if let names {
                let next=try await branches.prepareLocalNames(names)
                guard current==generation else { await branches.cancelLocal(next.token);return }
                draft=next
                issue=""
            } else if let plans {
                let next=try await branches.prepareLocalBudgets(plans)
                guard current==generation else { await branches.cancelLocal(next.token);return }
                draft=next
                issue=""
            } else if let budget {
                let next = try await branches.prepareLocalBudget(budget,cancel:voidExpense)
                guard current == generation else { await branches.cancelLocal(next.token); return }
                draft = next
                issue = ""
            } else if let entry {
                let next:WritableBranches.LocalPreview
                if paired && entry.kind == .amend {
                    guard !repair,let available else { throw FinanceError.stale }
                    next=try await branches.prepareLocalCorrections([entry]+partners,displayed:available)
                } else {
                    next = repair ? try await branches.prepareLocalRefund(entry) : try await branches.prepareLocal(entry)
                }
                guard current == generation else { await branches.cancelLocal(next.token); return }
                draft = next
                issue = ""
            } else {
                let text = try await branches.localSummary()
                let list=try await branches.decisionList()
                guard current == generation else { return }
                available=list
                selected.removeAll()
                detail = text
                issue = ""
                draft = nil
                input = EntityEntry()
                paired=false
                partners=[EntityEntry(kind:.amend)]
            }
        } catch {
            if current == generation {
                draft = nil
                detail = ""
                available=nil
                selected.removeAll()
                issue = "请核对联合备份的完整科目、流水和当前授权后重新读取。"
            }
        }
    }

    var body: some View {
        List {
            Button("返回分支") { reset(); dismiss() }.frame(minHeight: 48)
            Text("仅在恢复副本的独立流水区保存，不会发送或改动原账。")
            if !issue.isEmpty { Text(issue) }
            if let draft {
                Text(draft.detail)
                Button("确认保存") { Task { await run(confirm: draft.token) } }.frame(minHeight: 48)
                Button("取消") { reset(); Task { await run() } }.frame(minHeight: 48)
            } else if !detail.isEmpty {
                Text(detail).textSelection(.enabled)
                BranchProofRestore(branches:branches)
                SharedProofEditor { data in Task { await run(attachment:data) } }
                SharedRepaymentEditor { data in Task { await run(repayment:data) } }
                SharedSavingEditor { data in Task { await run(saving:data) } }
                SharedWatchEditor { data in Task { await run(watch:data) } }
                SharedScenarioEditor { data in Task { await run(scenario:data) } }
                SharedPositionEditor { data in Task { await run(position:data) } }
                SharedDueEditor { data in Task { await run(due:data) } }
                SharedClaimEditor { id,payments in Task { await run(claim:(id,payments)) } }
                EntityAuditPanel { id,page in
                    try await branches.auditPage(id,page)
                }
                DisclosureGroup("裁决本分支争议") {
                    TextField("来源组=候选操作，撤回填 0", text: $picks)
                    Button("预览来源复核，填 来源组=0 撤回") { Task { await run(source:true) } }.frame(minHeight:48)
                    if let available {
                        let graph=available.view
                        if graph.options.count>24 {
                            LinkedDecisionReview(graph:graph,restored:true,selected:$selected) { group in
                                Task { await run(choose:group) }
                            }
                        } else {
                        ForEach(graph.options.keys.sorted(),id:\.self) { id in
                            let group=graph.linked(id)
                            Text("对象 "+id)
                            ForEach(graph.heads[id] ?? [],id:\.self) { op in
                                if let cell=graph.options[id]?[op] {
                                    Text(graph.choiceDetail(id,candidate:cell,restored:true)).textSelection(.enabled)
                                    Button((selected[id]==op ? "已选择 ":"选择 ")+op) { selected[id]=op }.frame(minHeight:48)
                                }
                            }
                            if id==group.sorted().last {
                                Button("预览本组 \(group.count) 项") { Task { await run(choose:group) } }
                                    .disabled(!group.isSubset(of:Set(selected.keys))).frame(minHeight:48)
                            }
                        }
                        }
                    }
                }
                Section("本分支月报 · 最小单位") {
                    TextField("YYYY-MM", text: $month).onChange(of: month) { _, _ in reports = [] }
                    Button("查看历史") { Task { await monthAction(save: false) } }.frame(minHeight: 48)
                    Button("预览留存本版") { Task { await monthAction(save: true) } }.frame(minHeight: 48)
                    ForEach(reports.indices, id: \.self) { i in
                        let report = reports[i]
                        let previous = i == 0 ? nil : reports[i-1]
                        DisclosureGroup("第 \(i+1) 版 · 收入 \(report.totals.income) · 费用 \(report.totals.expense)") {
                            ProtectedMonthQuestionView(source:.branch(branches),report:report,version:i+1)
                            EntityMonthAmounts(report: report)
                            ForEach(report.changes(from: previous), id: \.self) { key in
                                Text(key + "\n" + (previous?.rows[key]?.value ?? "无") + " → " + (report.rows[key]?.value ?? "已移出"))
                            }
                        }
                    }
                }
                ChartRenameInput { raw in Task { await run(names:raw) } }
                LinkedBudgetInput { raw in Task { await run(plans:raw) } }
                DisclosureGroup("分支独立预算") {
                    TextField("费用分类代码或 *", text: $budgetScope)
                    TextField("首月 YYYY-MM", text: $month)
                    TextField("阈值百分比", text: $percent)
                    TextField("各月限额（最小单位，英文逗号分隔）", text: $caps)
                    Toggle("仅结转上月正余额", isOn: $carry)
                    TextField("同时撤销的消费编号（英文逗号分隔，最多 63 笔，可留空）",text:$voidExpense)
                    Button("预览预算修订") {
                        let fields = [budgetScope,month,carry ? "positive" : "none",percent] + caps.components(separatedBy: ",")
                        Task { await run(budget: fields) }
                    }.frame(minHeight: 48)
                }
                Picker("操作", selection: $input.kind) {
                    ForEach(EntityEntry.Kind.allCases.filter { $0 != .setup }, id: \.self) { Text($0.rawValue).tag($0) }
                }.onChange(of: input.kind) { _, new in paired=false; partners=[EntityEntry(kind:.amend)]; input = EntityEntry(kind: new) }
                if input.kind.maintenance {
                    TextField(input.kind.role == nil ? "来源或商户标识" : "代码（已有代码将修改）", text: $input.funding)
                    TextField(input.kind.role == nil ? "目标代码" : "显示名称", text: $input.other)
                    if input.kind.role != nil { Toggle("归档已有科目或分类", isOn: $input.archived) }
                } else if input.kind != .amend && input.kind != .void {
                    TextField("业务日 YYYY-MM-DD", text: $input.date)
                    TextField("资金科目代码", text: $input.funding)
                    TextField("分类或转入科目代码", text: $input.other)
                    if input.kind == .expense { Text("拆分时填 2 至 16 项，如 food=30,fees=8。下方金额填合计 38，均用最小单位。") }
                }
                if input.kind == .amend {
                    TextField("成组或改分类时填完整金额，如 food=40 或 food=31,fees=9", text: $input.other)
                }
                if !input.kind.maintenance && input.kind != .void { TextField("金额（最小单位）", text: $input.minor) }
                if input.kind == .amend || input.kind == .void || input.kind == .refund {
                    TextField("原流水编号", text: $input.original)
                }
                if input.kind == .amend {
                    Toggle("成组更正普通或拆分支出",isOn:$paired)
                    if paired, let available {
                        SplitCorrectionRows(graph:available.view,primary:input.original,rows:$partners)
                        Text("确认只修改当前恢复副本。")
                    }
                    Button("预览调低超额退款，填 0 撤销") { Task { await run(input,repair:true) } }.frame(minHeight:48).disabled(paired || !input.other.isEmpty)
                }
                Button("预览续记") { Task { await run(input) } }.frame(minHeight: 48)
            } else {
                Button("重新读取") { Task { await run() } }.frame(minHeight: 48)
            }
        }.disabled(busy).privacySensitive().task { await run() }
        .onDisappear { reset() }
        .onChange(of: phase) { _, new in if new != .active { reset(); dismiss() } }
    }
}
#endif
