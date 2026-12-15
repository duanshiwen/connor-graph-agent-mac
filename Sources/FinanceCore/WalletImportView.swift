import SwiftUI
import UniformTypeIdentifiers

struct WalletImportView: View {
    @Bindable var model: FinanceViewModel
    let journal: Journal
    @State private var picking = false
    @State private var source = ""
    @State private var expense = ""
    @State private var mappings = [String: String]()

    var body: some View {
        Form {
            if !model.walletEnabled {
                Text("账本来源密钥或写入权限不可用，暂时不能导入。")
            } else if model.hidden {
                Text("请先显示金额再导入。")
            } else {
                Section("微信、支付宝（CSV 或单表 XLSX）或合成银行模板（CSV）") {
                    Button("选择账单文件") { picking = true }.frame(minHeight: 48)
                    Text("最多 16 MiB。只读取本次选择的文件，确认前不会入账。")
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
                if let selection = model.walletSelection {
                    Section(selection.wallet.version) {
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

    var body: some View {
        let rows = review.rows
        return List {
            Section(rows.wallet.version + " · 共 " + String(rows.total) + " 行") {
                count("新增", rows.added)
                count("异常", rows.preview.invalid)
                count(rows.wallet == .bank ? "重复或已匹配" : "重复", rows.preview.duplicates)
                count("待核对", rows.preview.review)
                count("跳过", rows.excluded)
                if let prior = review.previous { Text("此前导入回执 " + prior) }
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
                Button("确认导入") { Task { await model.confirm() } }.frame(minHeight: 48)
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
