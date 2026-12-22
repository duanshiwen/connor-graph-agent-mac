import SwiftUI

struct AccountFields: View {
    @Binding var profile: AccountProfile
    let currency: Currency
    let creating: Bool

    var body: some View {
        TextField("账户别名", text: $profile.alias)
        TextField("四位尾号（可选）", text: $profile.suffix)
        if profile.kind == .liability {
            Picker("信用卡账单日",selection:$profile.statementDay) {
                Text("未填").tag(Int?.none)
                ForEach(1...31,id:\.self) { day in Text(String(day)).tag(Optional(day)) }
            }
            Picker("信用卡到期日",selection:$profile.dueDay) {
                Text("未填").tag(Int?.none)
                ForEach(1...31,id:\.self) { day in Text(String(day)).tag(Optional(day)) }
            }
            Text("两项独立记录，以实际账单为准，不会自动生成还款。")
        }
        if creating {
            Picker("类型", selection: $profile.kind) {
                Text("资产").tag(AccountKind.asset)
                Text("负债").tag(AccountKind.liability)
            }.onChange(of: profile.kind) { if profile.kind == .liability { profile.liquid = false } else { profile.statementDay=nil; profile.dueDay=nil } }
            TextField("启用日期 YYYY-MM-DD", text: $profile.day)
            Toggle("已知期初余额", isOn: Binding(get: { profile.balance != nil },
                             set: { profile.balance = $0 ? "0" : nil }))
            if profile.balance != nil {
                TextField("期初金额 · " + currency.rawValue + " 最小单位",
                  text: Binding(get: { profile.balance ?? "" }, set: { profile.balance = $0 }))
                Text(profile.kind == .asset ? "正数表示资产余额，负数表示透支。" : "正数表示欠款，负数表示溢缴。")
            } else { Text("期初余额未知时不会给出完整净资产。") }
            if profile.kind == .asset { Toggle("计入流动资金", isOn: $profile.liquid) }
        }
    }
}

struct AccountProfileView: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var profile: AccountProfile
    @State private var archived: Bool
    @State private var parent: String?
    @State private var revision: Int

    init(model: FinanceViewModel, journal: Journal, current: AccountRevision? = nil) {
        self.model = model
        self.journal = journal
        let value = current?.profile ?? AccountProfile(id: financeID(), kind: .asset, alias: "", suffix: "",
                                                       day: "", balance: nil, liquid: false)
        _profile = State(initialValue: value)
        _archived = State(initialValue: current?.archived ?? false)
        _parent = State(initialValue: journal.accountRequests?[value.id])
        _revision = State(initialValue: journal.history.count)
    }

    var body: some View {
        Form {
            if model.hidden {
                Text("显示金额后可管理账户。")
            } else {
                AccountFields(profile: $profile, currency: journal.ledger.currency, creating: parent == nil)
                if parent != nil {
                    Toggle("归档账户", isOn: $archived)
                    Text("归档后保留已入账记录，并停止向此账户记账。")
                }
                Button("预览账户设置") {
                    let draft = AccountRevision(profile: profile, archived: archived, parent: parent, revision: revision)
                    Task { await model.prepareAccount(draft, book: journal.bookID) }
                }.frame(minHeight: 48)
                if parent != nil {
                    Section("账户历史") {
                        ForEach(journal.history.values.filter { $0.command.account?.profile.id == profile.id }
                            .sorted { ($0.sequence ?? 0) > ($1.sequence ?? 0) }, id: \.id) { op in
                            if let value = op.command.account {
                                Text(value.profile.label + (value.archived ? " · 已归档" : " · 使用中"))
                                if value.profile.kind == .liability { Text(value.profile.cardDetails) }
                                Text(op.time.formatted())
                            }
                        }
                    }
                }
            }
        }.formStyle(.grouped)
    }
}
