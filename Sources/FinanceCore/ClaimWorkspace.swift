import SwiftUI

struct ClaimConfirmation: View {
    let model: FinanceViewModel
    let journal: Journal
    let claims: [ExpenseClaim]
    let verified: Set<String>

    var body: some View {
        Section("核对全部报销分摊") {
            Text("仅记录本机报销状态与分摊。不会代为提交、转账或新增消费。")
            if let balances = try? journal.claimBalances(claims) {
                ForEach(claims) { claim in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(claim.id + " · " + journal.accountLabel(claim.receivable)).bold()
                        Text((claim.status ?? .draft).label + " · " + (claim.due ?? "未设到账日期"))
                        if let balance = balances[claim.id] { ClaimTotals(model: model, balance: balance) }
                        ForEach(claim.lines + claim.settlements, id: \.transaction) { link in
                            let row = journal.ledger.transactions.first { $0.id == link.transaction }
                            Text((row?.business_date ?? "") + " · " + link.transaction)
                            Text((claim.lines.contains(link) ? "垫付 " : "冲减应收 ") + model.money(Int64(link.minor)))
                        }
                        if claim.documents.isEmpty { Text("未关联凭证") }
                        ForEach(claim.documents, id: \.self) { id in
                            Text((verified.contains(id) ? "已核验 " : "缺少原件 ") + id)
                        }
                    }
                }
            }
        }
    }
}

private struct ClaimTotals: View {
    let model: FinanceViewModel
    let balance: ClaimBalance
    var body: some View {
        LabeledContent("垫付", value: model.money(balance.advanced))
        LabeledContent("已到账", value: model.money(balance.received))
        LabeledContent("转自费", value: model.money(balance.personal))
        LabeledContent(balance.progress + " · 待收", value: model.money(balance.outstanding))
    }
}

struct ClaimWorkspace: View {
    let model: FinanceViewModel
    let service: FinanceService
    let journal: Journal
    @State private var selected = ""
    @State private var account = ""
    @State private var due = ""
    @State private var status = ExpenseClaim.Status.draft
    @State private var lines = [ExpenseClaim.Allocation]()
    @State private var settlements = [ExpenseClaim.Allocation]()
    @State private var documents = Set<String>()
    @State private var available = Set<String>()
    @State private var checkedFiles = false
    @State private var transaction = ""
    @State private var amount = ""
    private var saved: [ExpenseClaim] {
        journal.claimRevisionID.flatMap { journal.history[$0]?.command.claims?.claims } ?? []
    }
    private var candidates: [Posting] {
        journal.ledger.transactions.filter { row in
            row.original_tx_id == nil && row.entries.contains { $0.account == account }
        }
    }
    private func load(_ id: String) {
        let existing = saved.first { $0.id == id }
        account = existing?.receivable ?? ""
        due = existing?.due ?? ""
        status = existing?.status ?? .draft
        lines = existing?.lines ?? []
        settlements = existing?.settlements ?? []
        documents = Set(existing?.documents ?? [])
        transaction = ""
        amount = ""
    }
    private func allocate() {
        guard let row = candidates.first(where: { $0.id == transaction }),
              let entry = row.entries.first(where: { $0.account == account }),
              let minor = try? journal.ledger.currency.parse(amount) else {
            model.message = "请选择流水并填写正数金额。"
            return
        }
        let link = ExpenseClaim.Allocation(transaction: row.id, minor: String(minor))
        lines.removeAll { $0.transaction == row.id }
        settlements.removeAll { $0.transaction == row.id }
        if entry.amount > 0 { lines.append(link) } else { settlements.append(link) }
        transaction = ""
        amount = ""
        model.message = ""
    }
    private func review() {
        do {
            let item = ExpenseClaim(id: selected.isEmpty ? financeID() : selected, receivable: account,
                                    lines: lines, settlements: settlements, documents: documents.sorted(),
                                    status: status, due: due.isEmpty ? nil : due)
            var group = saved.filter { $0.id != item.id }
            group.append(item)
            let revision = try journal.claimRevision(group)
            let command = Mutation(requestID: financeID(), bookID: journal.bookID, currency: journal.ledger.currency,
                                   changes: [], claims: revision)
            Task { await model.preparePlanning(command) }
        } catch { model.message = "请检查日期、应收账户、垫付款、到账和已分配额度。" }
    }
    private func allocations(_ title: String, links: [ExpenseClaim.Allocation]) -> some View {
        Section(title) {
            ForEach(links, id: \.transaction) { link in
                Text(link.transaction + " · " + model.money(Int64(link.minor)))
                Button("移除此分摊", role: .destructive) {
                    lines.removeAll { $0.transaction == link.transaction }
                    settlements.removeAll { $0.transaction == link.transaction }
                }.frame(minHeight: 48)
            }
        }
    }
    private var totals: some View {
        Section("已确认的报销") {
            if let review = try? journal.currentClaims(available: available) {
                if !review.staleTransactions.isEmpty {
                    Text("关联流水已变更，请重新核对 " + review.staleTransactions.sorted().joined(separator: "、"))
                }
                ForEach(saved) { claim in
                    Text(claim.id + " · " + (claim.status ?? .draft).label)
                    if let balance = review.balances[claim.id] {
                        ClaimTotals(model: model, balance: balance)
                        if checkedFiles {
                            Text(balance.completeDocuments ? "已核验全部关联原件" :
                                balance.hasDocuments ? "缺少原件 " + balance.missingDocuments.joined(separator: "、") : "未关联原件")
                        }
                    } else { Text("垫付金额待复核") }
                }
            }
        }
    }
    var body: some View {
        Form {
            if !saved.isEmpty { totals }
            Section("登记报销") {
                Picker("报销单", selection: $selected) {
                    Text("新建").tag("")
                    ForEach(saved) { Text($0.id).tag($0.id) }
                }.onChange(of: selected) { load(selected) }
                Picker("应收账户", selection: $account) {
                    Text("请选择").tag("")
                    ForEach(journal.ledger.accounts.keys.sorted(), id: \.self) { id in
                        if journal.ledger.accounts[id] == .asset && !journal.archived.contains(id) {
                            Text(journal.accountLabel(id)).tag(id)
                        }
                    }
                }.disabled(!lines.isEmpty || !settlements.isEmpty)
                Picker("提交状态", selection: $status) {
                    ForEach(ExpenseClaim.Status.allCases, id: \.rawValue) { Text($0.label).tag($0) }
                }
                TextField("预计到账 YYYY-MM-DD，可选", text: $due)
            }
            Section("按流水分摊") {
                Text("先记录转入应收账户的垫付款。到账时从应收转回资金账户，转自费时从应收记入费用。")
                Picker("选择交易", selection: $transaction) {
                    Text("请选择").tag("")
                    ForEach(candidates) { row in
                        let value = row.entries.first { $0.account == account }?.amount
                        Text(row.business_date + " · " + model.money(value) + " · " + row.id).tag(row.id)
                    }
                }
                TextField("本单分摊金额 · " + journal.ledger.currency.rawValue, text: $amount)
                Button("添加或更新分摊") { allocate() }.frame(minHeight: 48)
            }
            allocations("垫付明细", links: lines)
            allocations("到账或转自费", links: settlements)
            Section("关联凭证") {
                Text("在凭证原件页导入后，可在这里勾选多份。")
                ForEach(available.union(documents).sorted(), id: \.self) { id in
                    Toggle((available.contains(id) ? "" : "待核验 ") + id, isOn: Binding(
                        get: { documents.contains(id) },
                        set: { if $0 { documents.insert(id) } else { documents.remove(id) } }))
                }
            }
            Button("预览报销分摊") { review() }.frame(minHeight: 48)
                .disabled(lines.isEmpty || !amount.isEmpty || !transaction.isEmpty)
        }.disabled(model.busy).privacySensitive().task {
            guard let verified = try? await service.verifiedClaimDocuments(), !Task.isCancelled else { return }
            available = verified
            checkedFiles = true
        }
    }
}
