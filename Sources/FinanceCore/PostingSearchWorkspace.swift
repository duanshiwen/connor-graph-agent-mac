import SwiftUI

struct PostingSearchWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    let create: () -> Void
    @State private var query = PostingSearch()

    var body: some View {
        @Bindable var vm = model
        if model.hidden {
            Text("显示金额后可查看流水和版本。")
        } else {
            List {
                if journal.heads.isEmpty {
                    Button("记第一笔", action: create).frame(minHeight: 48)
                } else {
                    filters
                    if let matches = results {
                        if matches.isEmpty { Text("没有匹配的流水。") }
                        ForEach(matches) { match in
                            Section(match.posting.business_date + (match.revoked ? " · 已撤销（撤销前）" : " · 有效")) {
                                Text(match.id)
                                LabeledContent("单笔借方合计", value: model.money(match.debit))
                                details(match.posting)
                                DisclosureGroup("版本记录 · 从旧到新") {
                                    ForEach(match.versions) { version in
                                        let label = version.replacement == nil ? "撤销" :
                                            (version.id == match.versions.first?.id ? "创建" : "更正")
                                        Text(label + " · 操作 " + version.id)
                                        if let tx = version.replacement {
                                            Text(tx.business_date)
                                            details(tx)
                                        }
                                    }
                                }
                                if journal.protectedOpenings?.contains(match.id) == true {
                                    Text("开户期初记录，不能单独更正或撤销。")
                                } else if !match.revoked {
                                    if match.posting.privateMerchant != nil {
                                        Button("按当前商户规则预览分类") {
                                            Task { await model.reviewRule(match) }
                                        }.frame(minHeight:48)
                                    }
                                    Button("更正这笔流水") {
                                        do {
                                            model.form = try Booking.edit(match, in: journal)
                                            create()
                                        } catch { model.message = "此流水无法在手工录入页更正。" }
                                    }.frame(minHeight: 48)
                                    Button("撤销这笔流水", role: .destructive) {
                                        Task { await model.prepare(reversing: match) }
                                    }.frame(minHeight: 48)
                                }
                            }
                        }
                    } else {
                        Text("请检查日期和金额筛选范围，金额请填写正整数。")
                    }
                }
            }.searchable(text: $vm.search, prompt: "账户、分类或日期")
        }
    }

    private var results: [PostingSearch.Match]? {
        var value = query
        value.text = model.search
        return try? value.results(in: journal)
    }

    private var filters: some View {
        Section {
            Picker("状态", selection: $query.status) {
                ForEach(PostingSearch.Status.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            DisclosureGroup("组合筛选") {
                TextField("开始日 YYYY-MM-DD", text: $query.from)
                TextField("截止日（不含） YYYY-MM-DD", text: $query.until)
                Picker("账户", selection: $query.account) {
                    Text("全部").tag("")
                    ForEach(journal.ledger.accounts.filter { $0.value != .income && $0.value != .expense }.keys.sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Picker("分类", selection: $query.category) {
                    Text("全部").tag("")
                    ForEach(journal.ledger.accounts.filter { $0.value == .income || $0.value == .expense }.keys.sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Text("按整笔借方合计筛选，含上下限。单位为 " + journal.ledger.currency.rawValue + " 最小货币单位。")
                TextField("最低金额", text: $query.minimum)
                TextField("最高金额", text: $query.maximum)
                Toggle("包含当前下级分类",isOn:$query.descendants)
                TextField("标签（仅当前有效关联）",text:$query.activeLabel)
                TextField("本机支付渠道（精确匹配）",text:$query.paymentChannel)
                TextField("本机商户（精确匹配）",text:$query.privateMerchant)
                TextField("来源强键（精确匹配）", text: $query.strongKey)
                TextField("退款对应的原交易 ID", text: $query.originalID)
            }
            Button("重置筛选") { query = PostingSearch(); model.search = "" }.frame(minHeight: 48)
        }
    }

    @ViewBuilder private func details(_ tx: Posting) -> some View {
        if let key = tx.strong_key { LabeledContent("来源强键", value: key) }
        if let original = tx.original_tx_id { LabeledContent("原交易", value: original) }
        if let channel=tx.paymentChannel { LabeledContent("本机支付渠道",value:channel) }
        if let merchant = tx.privateMerchant { LabeledContent("本机商户",value:merchant) }
        if let note = tx.note { Text(note) }
        ForEach(tx.entries.indices, id: \.self) { i in
            LabeledContent(tx.entries[i].account, value: model.money(tx.entries[i].amount))
        }
    }
}
