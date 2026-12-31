import SwiftUI

@MainActor struct AccountLedgerDialoguePanel: View {
    let model: AccountLedgerFeatureModel
    let book: String
    let owner: String
    var initial = ""
    @State private var started = false
    @State private var account = ""
    @State private var session: AccountLedgerDialogue?
    @State private var reply: AccountLedgerDialogue.Reply?
    @State private var input = ""
    @State private var failure = ""
    @State private var busy = false
    @State private var command = ""
    @State private var refresh = 0
    @State private var budgets: [(String,String)] = []
    @State private var loaded = false
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book }
    private var funding: [[String: ConnorJSONValue]] {
        model.accounts.filter { AccountLedgerContract.text($0,"id") != book+"_receivable" && ["asset","liability"].contains(AccountLedgerContract.text($0,"accountType")) && $0["archived"] != .bool(true) }
    }

    var body: some View {
        VStack(alignment: .leading,spacing: 10) {
            if initial.isEmpty {
            Text("当前预算").font(.headline)
            ForEach(budgets,id: \.0) { item in
                Button(item.1) {
                    if item.0.isEmpty { model.open("预算") } else { model.showBudget(item.0) }
                }.frame(minHeight: 40)
            }
            if loaded && budgets.isEmpty { Text("想给哪类开销定个上限？试试「餐饮预算 1500」。") }
            }
            GroupBox("和康纳记账 · 仅本机对话") {
                VStack(alignment: .leading,spacing: 8) {
                    Picker("付款账户",selection: $account) {
                        Text("请选择").tag("")
                        ForEach(funding.indices,id: \.self) { i in
                            Text(AccountLedgerContract.text(funding[i],"name")).tag(AccountLedgerContract.text(funding[i],"id"))
                        }
                    }.onChange(of: account) { _,_ in reply = nil; session = nil }
                    if let reply {
                        Text(reply.text)
                        ForEach(reply.ids.indices,id: \.self) { i in
                            Button("查看第 \(i+1) 笔") { model.showTransaction(reply.ids[i]) }.frame(minHeight: 40)
                        }
                        if reply.token != nil {
                            HStack {
                                Button("确认") { send("确认") }.disabled(!input.isEmpty)
                                Button("取消") { send("取消") }
                            }.frame(minHeight: 40)
                        }
                    }
                    if !failure.isEmpty { Text(failure).foregroundStyle(.red) }
                    HStack {
                        TextField("午饭 28，地铁 4 / 查账",text: $input).onSubmit { send(input) }
                        Button("发送") { send(input) }.disabled(input.isEmpty)
                    }.frame(minHeight: 40)
                }.padding(8).disabled(busy)
            }
            SharedLedgerPanel(model: model,owner: owner,book: book,session: session,
                token: reply?.transferable == true ? reply?.token : nil,locked: busy || !input.isEmpty) { reply = nil }
                .id(owner+"|"+book)
            LedgerContactPanel(model: model,book: book,owner: owner,command: $command)
        }
        .onAppear { if funding.count == 1,let only = funding.first { account = AccountLedgerContract.text(only,"id") } }
        .task(id: refresh) { if initial.isEmpty { await loadBudgets() } }
        .task {
            guard !started,!initial.isEmpty else { return }
            started = true
            input = initial
            await Task.yield()
            send(initial)
        }
        .onChange(of: model.transactions) { _,_ in refresh += 1 }
    }

    private func send(_ raw: String) {
        guard current,!busy,!raw.isEmpty else { return }
        if let intent = LedgerContactPanel.intent(raw) {
            command = intent
            input = ""
            return
        }
        let chat = session ?? AccountLedgerDialogue(service: model.runtime.service,book: book,owner: owner)
        session = chat
        busy = true
        failure = ""
        let selected = account
        let token = reply?.token
        Task {
            defer { busy = false }
            do {
                let result = try await chat.respond(raw,account: selected,token: token)
                guard current else { return }
                reply = result
                if !result.alertBudget.isEmpty { command = "target:"+result.alertBudget }
                input = ""
                if token != nil && result.token == nil { model.reload(); refresh += 1 }
            } catch {
                guard current else { return }
                if !["确认","好","对","可以","确实两笔"].contains(raw) { reply = nil }
                failure = error.localizedDescription
            }
        }
    }

    private func loadBudgets() async {
        guard current,let root = model.selectedBook else { return }
        let service = model.runtime.service
        let id = book
        let stamp = owner
        do {
            let result = try await Task.detached {
                try service.store.inContext(expected: stamp) { () -> [(String,String)] in
                    let text = AccountLedgerContract.text
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = TimeZone(identifier: text(root,"timeZone"))
                    formatter.dateFormat = "yyyy-MM-dd"
                    let date = formatter.string(from: Date())
                    let list = try service.budgets(bookID: id,limit: 200)
                    guard case .array(let rows)? = list["rows"] else { throw AccountLedgerError.invalid("预算待核对。") }
                    var items: [(String,String)] = []
                    for case .object(let plan) in rows where text(plan,"fromDate") <= date && date < text(plan,"toExclusive") {
                        let key = text(plan,"id")
                        let view = try service.budgetPreview(bookID: id,id: key,limit: 1)
                        let over = (Decimal(string: text(view,"overspentMinor")) ?? 0) > 0
                        let value = text(view,over ? "overspentMinor" : "remainingMinor")
                        let currency = text(plan,"currency")
                        let label = value.isEmpty ? "待核对" : (over ? "超出 " : "剩余 ") + ledgerMoney(value,currency) + " " + currency
                        items.append((key,text(plan,"name")+" · "+label))
                        if items.count == 4 { break }
                    }
                    return items
                }
            }.value
            guard current,!Task.isCancelled else { return }
            budgets = result
            loaded = true
        } catch { if current && !Task.isCancelled { budgets = [("","预算暂时无法汇总，查看详情")] } }
    }
}
