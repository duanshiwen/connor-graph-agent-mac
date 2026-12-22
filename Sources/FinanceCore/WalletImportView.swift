import SwiftUI
import UniformTypeIdentifiers

private struct BankTransferReview:View {
    let model:FinanceViewModel
    let journal:Journal
    @State private var originals=[String]()
    @State private var outgoing=""
    @State private var incoming=""
    @State private var from=""
    @State private var to=""
    @State private var left=""
    @State private var right=""
    private var assets:[String] {
        journal.ledger.accounts.keys.filter { journal.ledger.accounts[$0] == .asset && !journal.archived.contains($0) }.sorted()
    }
    @ViewBuilder private func side(_ title:String,_ document:Binding<String>,_ account:Binding<String>,_ source:Binding<String>) -> some View {
        Picker(title+"原件",selection:document) {
            Text("请选择").tag("")
            ForEach(originals,id:\.self) { Text($0).tag($0) }
        }.frame(minHeight:48)
        Picker(title+"账户",selection:account) {
            Text("请选择").tag("")
            ForEach(assets,id:\.self) { Text($0).tag($0) }
        }.frame(minHeight:48)
        TextField(title+"银行来源标识",text:source).frame(minHeight:48)
    }

    var body:some View {
        Section("从银行原件核对内部转账") {
            Text("先保存两份银行 CSV 原件，每份只含一笔同日同额的人民币转账。来源标识与导入时保持一致。")
            Button("读取已保存的原件") { Task { originals=await model.transferDocuments() } }.frame(minHeight:48)
            if !originals.isEmpty {
                side("转出",$outgoing,$from,$left)
                side("转入",$incoming,$to,$right)
                Button("预览配对") {
                    Task { await model.reviewTransfer(outgoing:outgoing,from:from,left:left,incoming:incoming,to:to,right:right) }
                }.frame(minHeight:48).disabled(outgoing.isEmpty || incoming.isEmpty || outgoing==incoming ||
                    from.isEmpty || to.isEmpty || from==to || left.isEmpty || right.isEmpty)
            }
            let active=journal.activeBankPairs
            ForEach(active.keys.sorted(),id:\.self) { id in
                if let pair=active[id] {
                    Text(pair.debit.day+" · "+pair.debit.account+" → "+pair.credit.account)
                    Text(model.money(pair.debit.amount))
                    Button("预览撤回配对") { Task { await model.reviewTransfer(undo:id) } }.frame(minHeight:48)
                }
            }
        }
    }
}

struct WalletImportView: View {
    @Bindable var model: FinanceViewModel
    let journal: Journal
    @State private var picking = false
    @State private var source = ""
    @State private var expense = ""
    @State private var mappings = [String: String]()
    @State private var cancelling: String?

    var body: some View {
        Form {
            if !model.walletEnabled {
                Text("账本来源密钥或写入权限不可用，暂时不能导入。")
            } else if model.hidden {
                Text("请先显示金额再导入。")
            } else if let value = model.walletProgress {
                Section("分段预检 · 尚未入账") {
                    progress(value)
                    if value.complete {
                        Button { Task { await model.finishPreflight() } } label: {
                            Text("按当前账本完整预览").frame(minHeight: 48)
                        }
                    }
                    Button { Task { await model.stopPreflight(value.id, discard: false) } } label: {
                        Text("暂停并保留进度").frame(minHeight: 48)
                    }
                }
            } else {
                if let paused = model.walletPaused {
                    Section("已暂停 · 重新选择相同文件和映射后继续") { progress(paused) }
                }
                Section("微信、支付宝（CSV 或单表 XLSX）或合成银行模板（CSV）") {
                    Button("选择账单文件") { picking = true }.frame(minHeight: 48)
                    Text("最多 16 MiB。只读取本次选择的文件，确认前不会入账。")
                }
                if model.walletSelection == nil && !journal.importBatches.isEmpty {
                    Section("已确认的本机导入批次") {
                        ForEach(journal.importBatches, id: \.id) { op in
                            Text((op.command.walletImport?.version ?? "") + " · " + op.id)
                            Button("预览撤回") {
                                Task { await model.reviewWithdrawal(op.id, revision: journal.history.count) }
                            }.frame(minHeight: 48)
                        }
                        if let result = model.withdrawalReview {
                            Text("此批次没有可自动撤回的项目 · " + result.batch)
                            ForEach(result.review, id: \.self) { id in Text("待人工复核 " + id) }
                        }
                    }
                }
                if model.walletSelection == nil && !journal.bankRecords.isEmpty {
                    let active = validLinks
                    Section("银行核对") {
                        Text("仅关联同一订单、日期、扣款账户和金额的有效钱包支出。解除后重新导入不会自动恢复。")
                        ForEach(bankRows, id: \.bank) { row in
                            VStack(alignment: .leading) {
                                Text(row.day + " · " + row.account + " · " + model.money(row.amount))
                                Text("银行凭据 " + String(row.bank.prefix(12)) + " · 第 " + String(row.line) + " 行")
                                if let id = row.target {
                                    Text(active.contains(id) ? "已关联 " + id : "原流水已变更，关联失效")
                                } else {
                                    Text("待核对")
                                }
                                Button(row.target == nil ? "核对钱包流水" : "解除关联") {
                                    Task { await model.reviewBank(row.bank) }
                                }.frame(minHeight: 48)
                            }
                        }
                    }
                }
                if model.walletSelection == nil && journal.ledger.currency == .CNY {
                    BankTransferReview(model:model,journal:journal)
                }
                if let selection = model.walletSelection {
                    Section(selection.wallet.version) {
                        let suggestions = journal.suggestedMappings(selection)
                        if !suggestions.isEmpty {
                            Menu("复用已确认的渠道设置") {
                                ForEach(suggestions) { row in
                                    Button(row.value.sourceAccount + " · " + row.value.expense + " · " + String(row.id.prefix(8))) {
                                        source = row.value.sourceAccount
                                        expense = row.value.expense
                                        mappings = row.value.channels
                                    }
                                }
                            }.frame(minHeight: 48)
                        }
                        Text("确认导入时，渠道设置随本机加密日志保存。请核对来源和扣款账户。")
                        if selection.wallet == .bank {
                             Text("仅支持合成模板。请使用原钱包标识。渠道订单只与已有分录核对，未匹配的订单不会入账。")
                         }
                         TextField("稳定的钱包标识，例如 wallet01", text: $source)
                            .autocorrectionDisabled()
                        Text("同一钱包每次使用相同标识，不同钱包分开填写。限 1–128 位英文字母、数字、下划线或连字符，区分大小写。")
                        Picker("费用分类", selection: $expense) {
                            Text("请选择").tag("")
                            ForEach(accounts([.expense]), id: \.self) { Text($0).tag($0) }
                        }
                    }
                    Section("支付渠道与实际扣款账户") {
                        ForEach(selection.channels, id: \.self) { channel in
                            Picker(channel, selection: Binding(get: { mappings[channel] ?? "" }, set: { mappings[channel] = $0 })) {
                                Text("待核对").tag("")
                                ForEach(accounts([.asset, .liability]), id: \.self) { Text($0).tag($0) }
                            }
                        }
                    }
                    if selection.wallet == .wechat {
                        Text("分段预检支持微信 UTF-8 CSV，首行为表头，每笔一行，无引号，使用 LF 换行。")
                        Button {
                            let map = WalletMapping(sourceAccount: source, expense: expense,
                                                    channels: mappings.filter { !$0.value.isEmpty })
                            Task { await model.beginPreflight(map) }
                        } label: {
                            Text(model.walletPaused == nil ? "分段预检" : "继续分段预检").frame(minHeight: 48)
                        }.disabled(source.isEmpty || expense.isEmpty)
                    }
                    Button("预览导入") {
                        let map = WalletMapping(sourceAccount: source, expense: expense,
                                                channels: mappings.filter { !$0.value.isEmpty })
                        Task { await model.review(map) }
                    }.disabled(source.isEmpty || expense.isEmpty || (selection.wallet == .bank && (mappings["银行"] ?? "").isEmpty)).frame(minHeight: 48)
                    Button("取消", role: .cancel) { Task { await model.cancel() } }.frame(minHeight: 48)
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.findPausedWallet() }
        .task(id: model.walletProgress?.id) {
            if let id = model.walletProgress?.id { await model.advancePreflight(id) }
        }
        .onDisappear {
            if let id = model.walletProgress?.id {
                Task { await model.stopPreflight(id, discard: false) }
            }
        }
        .confirmationDialog("取消本次预检并删除进度？已入账流水不受影响。",
                            isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
                            presenting: cancelling) { id in
            Button("确认取消预检", role: .destructive) { Task { await model.stopPreflight(id, discard: true) } }
            Button("返回", role: .cancel) {}
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText, UTType(filenameExtension: "xlsx")].compactMap { $0 }) { result in
            guard case let .success(url) = result else { return }
            Task { @MainActor in await model.pickWallet(url) }
        }
        .onChange(of: model.walletSelection?.id) {
            source = ""
            expense = ""
            mappings = [:]
        }
    }

    @ViewBuilder
    private func progress(_ value: WalletPreflight.Progress) -> some View {
        ProgressView(value: Double(value.checked), total: Double(value.total))
        Text("已检查 \(value.checked) / \(value.total) 行")
        Button(role: .destructive) { cancelling = value.id } label: {
            Text("取消分段预检").frame(minHeight: 48)
        }
    }

    private var bankRows: [BankEvidence] {
        journal.bankRecords.values.sorted { ($0.day, $0.bank) > ($1.day, $1.bank) }
    }

    private var validLinks: Set<String> {
        let records = journal.bankRecords
        let links = Dictionary(grouping: records.values, by: { $0.target })
        return Set(journal.ledger.transactions.compactMap { tx in
            links[tx.id]?.first?.matches(tx, in: journal) == true ? tx.id : nil
        })
    }

    private func accounts(_ kinds: [AccountKind]) -> [String] {
        journal.ledger.accounts.filter { kinds.contains($0.value) && !journal.archived.contains($0.key) }.keys.sorted()
    }
}

struct WalletReviewView: View {
    @Bindable var model: FinanceViewModel
    let review: WalletReview
    @State private var rechecked=false
    @State private var receiving=""
    @State private var liability=""

    var body: some View {
        let rows = review.rows
        return List {
            Section(rows.wallet.version + " · 共 " + String(rows.total) + " 行") {
                Text("文件 " + String(rows.preview.fileHash.prefix(12)))
                if let first = rows.firstDay, let last = rows.lastDay {
                    Text("可解析明细覆盖 \(first) 至 \(last)（含失败和待核对）")
                }
                Text(rows.totals)
                count("新增", rows.added)
                count("异常", rows.preview.invalid)
                count(rows.wallet == .bank ? "重复或已匹配" : "重复", rows.preview.duplicates)
                count("待核对", rows.preview.review)
                if !rows.statusReview.isEmpty { count("状态变化，保留原账待复核",rows.statusReview) }
                count("跳过", rows.excluded)
                if let prior = review.previous { Text("此前导入回执 " + prior) }
            }
            if !rows.incomplete.isEmpty {
                Section("仅保存状态供下次复核，放弃当前批量预览") {
                    ForEach(rows.incomplete,id:\.line) { item in
                        Button("核对第 \(item.line) 行 · \(item.state) · "+model.money(item.amount)) {
                            Task { await model.reviewStatus(item) }
                        }.frame(minHeight:48)
                    }
                }
            }
            if !rows.refunds.isEmpty {
                Section("待找原单 · 请核实到账后单独确认，本次不入账") {
                    if let book=model.journal {
                        Picker("实际到账资产",selection:$receiving) {
                            Text("请选择").tag("")
                            ForEach(book.ledger.accounts.keys.filter { book.ledger.accounts[$0] == .asset && !book.archived.contains($0) }.sorted(),id:\.self) { Text($0).tag($0) }
                        }
                        Picker("专用暂记负债",selection:$liability) {
                            Text("请选择").tag("")
                            ForEach(book.ledger.accounts.keys.filter { book.ledger.accounts[$0] == .liability && !book.archived.contains($0) }.sorted(),id:\.self) { Text($0).tag($0) }
                        }
                    }
                    ForEach(rows.refunds, id: \.key) { item in
                        Button("只核对第 \(item.line) 行退款，放弃批量预览") {
                            Task { await model.reviewDeposit(item,asset:receiving,liability:liability) }
                        }.disabled(receiving.isEmpty || liability.isEmpty || model.busy).frame(minHeight:48)
                        LabeledContent("第 \(item.line) 行 · \(item.day)", value: model.money(item.amount))
                    }
                }
            }
            if let draft = review.approval {
                Section("导入预览") {
                    ForEach(draft.command.bankEvidence ?? [], id: \.bank) { row in
                        LabeledContent("第 " + String(row.line) + " 行 · " + (row.target == nil ? "保存待核对记录" : "关联已有流水"),
                                       value: row.account + " · " + model.money(row.amount))
                    }
                    if draft.command.bankEvidence != nil { Text("银行核对记录只保存凭据，不重复入账。") }
                    LabeledContent("净消费", value: model.money(draft.before.expense) + " → " + model.money(draft.after.expense))
                    ForEach(draft.command.changes.indices, id: \.self) { index in
                        if let tx = draft.command.changes[index].replacement {
                            Text("第 " + String(rows.added[index]) + " 行 · " + tx.business_date)
                            ForEach(tx.entries.indices, id: \.self) { i in
                                LabeledContent(tx.entries[i].account, value: model.money(tx.entries[i].amount))
                            }
                        }
                    }
                }
                if !rows.recovered.isEmpty {
                    ForEach(rows.recovered.keys.sorted(),id:\.self) { line in
                        Text("第 \(line) 行 · 上次记录为"+(rows.recovered[line] ?? "")+"，本次成功")
                    }
                    Toggle("已逐笔重新核对付款凭据",isOn:$rechecked).frame(minHeight:48)
                }
                Button("确认导入") { Task { await model.confirm(rechecked:rechecked) } }
                    .disabled(!rows.recovered.isEmpty && !rechecked).frame(minHeight:48)
            } else {
                Text("没有新增流水，账本未修改。")
            }
            Button(review.approval == nil ? "返回" : "取消", role: .cancel) {
                Task { await model.cancel() }
            }.frame(minHeight: 48)
        }
    }

    private func count(_ title: String, _ lines: [Int]) -> some View {
        DisclosureGroup(title + " " + String(lines.count)) {
            Text(lines.map { String($0) }.joined(separator: "、"))
        }.disabled(lines.isEmpty)
    }
}

struct OriginalLibrary: View {
    let service: FinanceService
    let hidden: Bool
    @Bindable var model: FinanceViewModel
    let journal: Journal
    let mail: FinanceSelectedMail?
    @State private var mailDraft: FinanceService.OriginalPreview?
    @State private var mailAvailable = false
    @State private var selected = ""
    @State private var recognized = ""
    @State private var reuse:ReceiptPair.Match?
    @State private var recognizedDocument = ""
    @State private var previewID = ""
    @State private var draft: FinanceService.OriginalPreview?
    @State private var ids = [String]()
    @State private var picking = false
    @State private var busy = false
    @State private var status = ""
    @State private var token = UUID()
    @State private var export: FinanceService.OriginalExport?
    @State private var file: EncryptedJournalFile?
    @State private var saving = false
    @State private var restoring = false
    @State private var material = ""

    var body: some View {
        Form {
            if hidden {
                Text("请先显示金额再管理原件。")
            } else {
                #if FINANCE_ISOLATED_TESTS
                if let access=model.entityAccess {
                    OriginalRetirementPanel(service:service,access:access,transport:model.noticeTransport,
                        ids:Array(Set(ids).union(journal.retiredOriginalIDs ?? [])).sorted())
                }
                #endif
                if let mail, mailAvailable && draft == nil && export == nil {
                    Section("邮件原件 · 仅本次") {
                        LabeledContent("邮箱", value: mail.mailbox)
                        LabeledContent("发件人", value: mail.sender)
                        LabeledContent("日期", value: mail.date.formatted())
                        if let file = mail.attachment {
                            LabeledContent("附件", value: file.name)
                            Text(file.mime + " · " + String(file.size) + " 字节")
                            Text("仅核对这一个本机缓存附件，不读取正文，不下载或解析，不改变已读状态。")
                        } else {
                            Text("仅读取选中这一封邮件在本机的完整纯文本正文，最多 1 MiB。不含附件，不联网，不更改已读状态，不自动入账。")
                        }
                        if let mailDraft {
                            Text("内容 " + String(mailDraft.byteCount) + " 字节，尚未保存。")
                            if let id = mailDraft.reuseID { Text("内容一致，将复用原件 " + id) }
                            Button(mailDraft.reuseID == nil ? "确认加密保存原件" : "确认复用") {
                                run {
                                    defer { self.mailDraft = nil; mailAvailable = false }
                                    try await service.confirmSelectedMail(mail, id: mailDraft.id)
                                    ids = try await service.originalIDs()
                                    status = mailDraft.reuseID == nil ? "已作为原件保存。" : "已复用原件。"
                                }
                            }.frame(minHeight: 48)
                        } else {
                            Button(mail.attachment == nil ? "仅授权读取这封邮件" : "仅授权读取这个附件") {
                                run {
                                    do { mailDraft = try await service.authorizeSelectedMail(mail) }
                                    catch { mailAvailable = false; throw error }
                                }
                            }.frame(minHeight: 48)
                        }
                        Button("撤销本次授权", role: .cancel) { discard() }.frame(minHeight: 48)
                    }
                }
                Section("本机加密原件") {
                    Text("支持 PDF、图片、CSV 和 XLSX，每份最多 16 MiB。保存时不解析或入账，不含在当前账本备份中。")
                    if let export {
                        Text("备份单份原件 " + String(export.originalID.prefix(12)) + "。请分开保管文件和恢复码，丢失后无法找回。")
                        if let item = export.claim { Text("已核对报销单 " + item.claim) }
                        Text(export.material).font(.system(.body, design: .monospaced))
                        SecureField("五分钟内重新输入恢复码", text: $material)
                        Button("确认并选择保存位置") {
                            run {
                                defer { material = ""; self.export = nil }
                                let bytes = try await service.confirmOriginalExport(export.id, reentered: material)
                                file = EncryptedJournalFile(bytes)
                                saving = true
                            }
                        }.disabled(material.isEmpty).frame(minHeight: 48)
                        Button("取消", role: .cancel) { discard() }.frame(minHeight: 48)
                    } else if let draft {
                        Text("待保存 " + String(draft.byteCount) + " 字节，共 " + String(draft.partCount) + " 块")
                        if let id = draft.reuseID { Text("内容一致，将复用原件 " + id) }
                        Button(draft.reuseID == nil ? "确认加密保存到本机" : "确认复用") {
                            run {
                                try await service.confirmOriginal(draft.id)
                                self.draft = nil
                                ids = try await service.originalIDs()
                                status = draft.reuseID == nil ? "已加密保存。" : "已复用原件。"
                            }
                        }.frame(minHeight: 48)
                        Button("取消", role: .cancel) { discard() }.frame(minHeight: 48)
                    } else if mailDraft == nil {
                        Button("选择原件") { material = ""; restoring = false; picking = true }.frame(minHeight: 48)
                    }
                    if !status.isEmpty { Text(status) }
                }
                if draft == nil && export == nil && mailDraft == nil {
                    Section("单原件备份与恢复") {
                        Text("含标识最多 16 MiB。仅接受当前账号、代次和账本的备份。确认后另存一份，不覆盖已有原件。")
                        SecureField("输入原件恢复码", text: $material)
                        Button("选择备份并核对") { restoring = true; picking = true }
                            .disabled(material.isEmpty).frame(minHeight: 48)
                    }
                    if !ids.isEmpty || !journal.originalLinks.isEmpty {
                        linkSection
                    }
                    Section("本机文字预览") {
                        Text("仅在点击后读取文字，不自动入账。支持最多 8 页未加密 PDF，1600 万像素以内的单张 PNG、JPEG、HEIC，或带明确标签的 64 KiB 以内纯文本。识别结果请对照原件核实。")
                        if !recognized.isEmpty {
                            ReceiptTextPreview(id: previewID, text: recognized).privacySensitive()
                            let candidates = ReceiptFields.matching(recognized, in: journal)
                            Text("同日同额同向候选 \(candidates.count) 笔。请逐笔核对，未自动关联。")
                            ForEach(candidates, id: \.id) { row in
                                let others = journal.originalLinks.filter { $0.key != recognizedDocument && $0.value[row.id] != nil }
                                if !others.isEmpty {
                                    let count = others.filter { $0.value[row.id]?.head == journal.heads[row.id] }.count
                                    Text("此流水另有关联原件 \(others.count) 件（同版本 \(count) 件），请核对是否同一凭证。")
                                }
                                if journal.originalLinks[recognizedDocument]?[row.id] == nil,
                                   let head = journal.heads[row.id] {
                                    Button("预览关联 " + String(row.id.suffix(8)) + " · " + row.entries.map(\.account).joined(separator: " / ")) {
                                        let document = recognizedDocument
                                        Task { await model.reviewOriginal(document, transaction: row.id, attaching: true, expected: head) }
                                    }.frame(minHeight: 48)
                                }
                            }
                            Button("关闭预览") { recognized = "" }.frame(minHeight: 48)
                        }
                    }
                    if let reuse,reuse.revision==journal.history.count,journal.heads[reuse.transaction]==reuse.head {
                        Section("两项编号一致，已有一件关联当前版本") {
                            Text("流水 "+reuse.transaction+" · 原件 "+reuse.document)
                            Button("预览关联至同一流水，保留两件原件且不新增收支") {
                                Task { await model.reviewOriginal(reuse.document,transaction:reuse.transaction,attaching:true,
                                                               expected:reuse.head,revision:reuse.revision) }
                            }.frame(minHeight:48)
                        }
                    }
                    Section("原件完整性") {
                        ForEach(ids, id: \.self) { id in
                            Button("本机识别文字 · " + String(id.prefix(12))) {
                                let generation = token
                                run {
                                    let value = try await service.previewOriginalText(id)
                                    guard generation == token, !model.locked, !model.hidden else { return }
                                    previewID = String(id.prefix(12))
                                    recognizedDocument = id
                                    recognized = value
                                }
                            }.frame(minHeight: 48)
                            if !recognized.isEmpty && id != recognizedDocument {
                                Button("与预览原件核对 · " + String(id.prefix(12))) {
                                    let first = recognizedDocument
                                    let generation = token
                                    run {
                                        let (value,match)=try await service.compareForReuse(first,id)
                                        guard generation == token, !model.locked, !model.hidden else { return }
                                        reuse=match
                                        status = String(first.prefix(12)) + " 与 " + String(id.prefix(12))
                                            + " · " + value + " 两件原件均保留，关联流水需另行确认。"
                                    }
                                }.frame(minHeight: 48)
                            }
                            if let version = journal.claimRevisionID,
                               let rows = journal.history[version]?.command.claims?.claims {
                                ForEach(rows.filter { $0.documents.contains(id) }) { row in
                                    Button("导出报销单 " + row.id + " 的凭证 " + String(id.prefix(12))) {
                                        run {
                                            material = ""
                                            export = try await service.beginOriginalExport(id, claim: .init(revision: version, claim: row.id, blob: id))
                                        }
                                    }.frame(minHeight: 48)
                                }
                            }
                            Button("备份 " + String(id.prefix(12))) {
                                run {
                                    material = ""
                                    export = try await service.beginOriginalExport(id)
                                }
                            }.frame(minHeight: 48)
                            Button("校验 " + String(id.prefix(12))) {
                                run {
                                    let gaps = try await service.missingOriginalParts(id)
                                    if gaps.isEmpty {
                                        let bytes = try await service.readOriginal(id)
                                        status = String(id.prefix(12)) + " 完整，共 " + String(bytes.count) + " 字节。"
                                    } else {
                                        status = String(id.prefix(12)) + " 缺失或损坏的块序号为 " + gaps.map(String.init).joined(separator: "、")
                                    }
                                }
                            }.frame(minHeight: 48)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task(id: hidden) {
            if hidden { discard(); return }
            if let mail { mailAvailable = await service.acceptsMail(mail) }
            do { ids = try await service.originalIDs() }
            catch { status = "暂时无法读取原件目录。" }
        }
        #if FINANCE_ISOLATED_TESTS
        .onReceive(NotificationCenter.default.publisher(for:.connorOriginalRetired).receive(on:DispatchQueue.main)) {_ in
            discard();selected="";previewID="";recognizedDocument="";ids=[]
            Task {await model.refresh();ids=(try? await service.originalIDs()) ?? []}
        }
        #endif
        .onDisappear { discard() }
        .privacySensitive()
        .fileExporter(isPresented: $saving, document: file, contentType: .data, defaultFilename: "ConnorOriginal.cnfb") { result in
            file = nil
            switch result {
            case .success: status = "已导出加密原件。"
            case .failure: status = "未保存，请检查空间和权限。"
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: restoring ? [.data] : [.pdf, .image, .commaSeparatedText,
            UTType(filenameExtension: "xlsx")].compactMap { $0 }) { result in
            guard case let .success(url) = result, !hidden else { return }
            run {
                defer { material = "" }
                if restoring {
                    draft = try await service.inspectPickedOriginalBackup(url, material: material)
                    status = "已校验备份，确认后将另存一份。"
                } else { draft = try await service.preparePickedOriginal(url) }
            }
        }
    }

    private var linkSection: some View {
        let links = journal.originalLinks
        return Section("关联流水") {
            Picker("选择原件", selection: $selected) {
                Text("请选择").tag("")
                ForEach(Set(ids).union(links.keys).sorted(), id: \.self) { id in
                    Text(String(id.prefix(12)) + (ids.contains(id) ? "" : " · 缺少原件")).tag(id)
                }
            }
            if !selected.isEmpty {
                ForEach((links[selected] ?? [:]).keys.sorted(), id: \.self) { txID in
                    let valid = journal.heads[txID] == links[selected]?[txID]?.head
                    if !valid && ids.contains(selected) && journal.ledger.transactions.contains(where: { $0.id == txID }) {
                        Button("重新核对当前版本 · " + txID) {
                            Task { await model.reviewOriginal(selected, transaction: txID, attaching: true) }
                        }.frame(minHeight: 48)
                    }
                    Button((valid ? "解除关联 · " : "解除失效关联 · ") + txID) {
                        Task { await model.reviewOriginal(selected, transaction: txID, attaching: false) }
                    }.frame(minHeight: 48)
                }
                if ids.contains(selected) {
                    DisclosureGroup("选择要关联的流水") {
                        ForEach(journal.ledger.transactions, id: \.id) { tx in
                            if links[selected]?[tx.id] == nil {
                                Button {
                                    Task { await model.reviewOriginal(selected, transaction: tx.id, attaching: true) }
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(tx.business_date + " · " + tx.id)
                                        if let entry = tx.entries.first {
                                            Text(entry.account + " · " + model.money(entry.amount))
                                        }
                                    }.frame(minHeight: 48)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !hidden else { return }
        busy = true
        status = ""
        recognized = ""
        reuse=nil
        let current = token
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch { status = "操作未完成，请检查文件、权限和可用空间后重试。" }
            if current != token { discard() }
        }
    }

    private func discard() {
        token = UUID()
        if let mail {
            mail.revoke()
            Task { await service.revokeSelectedMail(mail) }
        }
        mailDraft = nil
        mailAvailable = false
        reuse=nil
        recognized = ""
        if let draft { Task { await service.cancelOriginal(draft.id) } }
        if export != nil { Task { await service.cancel() } }
        file = nil
        saving = false
        export = nil
        material = ""
        draft = nil
        status = ""
    }
}

private struct ReceiptTextPreview: View {
    let id, text: String

    var body: some View {
        let candidates = ReceiptFields(text)
        VStack(alignment: .leading, spacing: 8) {
            Text("原件 " + id + " · 候选字段").font(.headline)
            Text("行号对应下方识别原文。金额按人民币显示，未识别的字段保持未知。")
            ForEach(candidates.fields, id: \.line) { field in
                LabeledContent("第 " + String(field.line) + " 行 · " + field.label, value: field.value)
            }
            if candidates.fields.isEmpty { Text("未找到符合格式的候选字段。") }
            if candidates.truncated { Text("候选超过 20 条，仅显示前 20 条。") }
            Divider()
            Text("识别原文").font(.headline)
            Text(verbatim: text)
        }
    }
}
