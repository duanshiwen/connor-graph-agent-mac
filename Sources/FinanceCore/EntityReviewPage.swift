#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI

struct LinkedDecisionReview:View {
    let graph:EntityStream
    let restored:Bool
    @Binding var selected:[String:String]
    let preview:(Set<String>)->Void

    private var roots:[String] {
        var result=[String]()
        var covered=Set<String>()
        for id in graph.conflicts.sorted() where !covered.contains(id) {
            let group=graph.linked(id)
            guard !group.isEmpty else { continue }
            covered.formUnion(group)
            result.append(id)
        }
        return result
    }

    var body:some View {
        ForEach(roots,id:\.self) { id in
            DecisionPage(graph:graph,restored:restored,ids:graph.linked(id).sorted(),selected:$selected,preview:preview)
        }
    }

    private struct DecisionPage:View {
        let graph:EntityStream
        let restored:Bool
        let ids:[String]
        @Binding var selected:[String:String]
        let preview:(Set<String>)->Void
        @State private var offset=0
        var body:some View {
            let start=offset<ids.count ? offset : 0
            let page=Array(ids.dropFirst(start).prefix(24))
            let single=page.filter { graph.heads[$0]?.count==1 }
            let count=ids.filter { selected[$0] != nil }.count
            Text("本组已选 \(count) / \(ids.count) 项 · 第 \(start+1)–\(start+page.count) 项")
            ForEach(page,id:\.self) { id in
                Text("对象 "+id)
                ForEach(graph.heads[id] ?? [],id:\.self) { op in
                    if let cell=graph.options[id]?[op] {
                        Text(graph.choiceDetail(id,candidate:cell,restored:restored)).textSelection(.enabled)
                        Button((selected[id]==op ? "已选择 ":"选择 ")+op) { selected[id]=op }.frame(minHeight:48)
                        if !restored && ids.count<=24 && ids.allSatisfy({ graph.options[$0]?[op] != nil }) {
                            Button("预览整组 "+op) {
                                for key in ids { selected[key]=op }
                                preview(Set(ids))
                            }.frame(minHeight:48)
                        }
                    }
                }
            }
            if ids.count>24 {
                if !single.isEmpty {
                    Button("已核对本页 \(single.count) 个唯一版本") {
                        for id in single { selected[id]=graph.heads[id]?.first }
                    }.frame(minHeight:48)
                }
                HStack {
                    Button("上一页") { offset=start-24 }.disabled(start==0).frame(minHeight:48)
                    Button("下一页") { offset=start+24 }.disabled(start+24>=ids.count).frame(minHeight:48)
                }.buttonStyle(.borderless)
            }
            Button("预览本组 \(ids.count) 项") { preview(Set(ids)) }
                .disabled(count != ids.count).frame(minHeight:48)
        }
    }
}

struct SplitCorrectionRows: View {
    let graph:EntityStream
    let primary:String
    @Binding var rows:[EntityEntry]

    private struct Row:View {
        let graph:EntityStream
        let options:[Posting]
        let number:Int
        @Binding var item:EntityEntry

        var body:some View {
            Picker("第 "+String(number)+" 笔支出",selection:$item.original) {
                Text("请选择").tag("")
                ForEach(options) { tx in
                    Text(tx.business_date + " · " + tx.id.suffix(8)).tag(tx.id)
                }
            }.onChange(of:item.original) { _,_ in
                item.kind = .amend
                item.other=""
                item.minor=""
            }
            if let original=graph.values[item.original] { Text(original.value) }
            Toggle("撤销这笔并保留原记录",isOn:Binding(get:{ item.kind == .void },set:{ remove in
                item.kind = remove ? .void : .amend
                item.other=""
                item.minor=""
            })).frame(minHeight:48)
            if item.kind == .amend {
                TextField("完整新分类和金额",text:$item.other)
                TextField("新合计（最小单位）",text:$item.minor)
            }
        }
    }

    private func eligibleExpenses()->[Posting] {
        guard let projection=try? EntityLedger(graph) else { return [] }
        let all=projection.ledger.transactions
        let refunded=Set(all.compactMap { $0.original_tx_id })
        return all.filter { row in
            row.original_tx_id==nil && !refunded.contains(row.id) && (2...17).contains(row.entries.count) &&
            (row.entries.last?.amount ?? 0)<0 &&
            row.entries.allSatisfy { !projection.archived.contains($0.account) } &&
            row.entries.dropLast().allSatisfy { $0.amount>0 && projection.ledger.accounts[$0.account] == .expense }
        }
    }
    var body:some View {
        let available=eligibleExpenses()
        Text("共 "+String(rows.count+1)+" 笔，一次确认。任一版本变化须重新预览。")
        ForEach(rows.indices,id:\.self) { index in
            let taken=Set(rows.indices.filter { $0 != index }.map { rows[$0].original })
            let choices=available.filter { $0.id != primary && !taken.contains($0.id) }
            Row(graph:graph,options:choices,number:index+2,item:$rows[index])
        }
        Button("再选一笔") { rows.append(EntityEntry(kind:.amend)) }
            .disabled(rows.count >= 63).frame(minHeight:48)
        Button("移除最后一笔") { if rows.count > 1 { rows.removeLast() } }
            .disabled(rows.count <= 1).frame(minHeight:48)
    }
}

private struct FrozenCashTrial: View {
    let report: EntityStream.Month
    @State private var accounts = ""
    @State private var income = ""
    @State private var expense = ""
    @State private var paid = "0"
    @State private var includeDue = false
    @State private var includeSaving = false
    @State private var result = ""
    var body: some View {
        DisclosureGroup("按已核对余额试算六个月") {
            Text("可核对账户 "+report.eligible.sorted().joined(separator:"、"))
            TextField("账户=余额，英文逗号分隔（最小单位）",text:$accounts)
            TextField("预计每月收入",text:$income)
            TextField("预计每月支出",text:$expense)
            TextField("首月支出中已从期初扣除的金额",text:$paid)
            if !report.savings.isEmpty {
                Toggle("期初一次扣除所选账户已核对的储蓄预留",isOn:$includeSaving).frame(minHeight:48)
            }
            if !report.dues.isEmpty {
                Toggle("另扣次月起六个月内的待付订阅（手工支出须排除这些项目）",isOn:$includeDue).frame(minHeight:48)
                if includeDue {
                    ForEach(report.dues.keys.sorted(),id:\.self) { id in
                        if let due=report.dues[id],due.suspended || ["open","delay"].contains(due.fields[4]) {
                            Text("\(due.date) · \(due.fields[0]) · \(due.amount)"+(due.suspended ? " · 须重新核对" : ""))
                        }
                    }
                }
            }
            Button("核对并试算") {
                do {
                    let trial = try report.trial(accounts,income:income,expense:expense,paid:paid,includeDue:includeDue,includeSaving:includeSaving)
                    let rows = trial.balances.enumerated().map { "第 \($0.offset+1) 月末 \($0.element)" }
                    let warning = trial.firstShortfall.map { "首次不足为第 \($0) 月" } ?? "六个月内无不足"
                    result = warning+"。仅试算，不保存。\n"+rows.joined(separator:"\n")
                } catch { result = "请核对版本、账户及金额，排除应收和已归档账户。" }
            }.frame(minHeight:48)
            if !result.isEmpty { Text(result) }
        }.onChange(of:[accounts,income,expense,paid]) { _,_ in result = "" }
         .onChange(of:includeSaving) { _,_ in result = "" }
         .onChange(of:includeDue) { _,_ in result = "" }
         .onChange(of:report) { _,_ in accounts = ""; result = ""; includeDue = false; includeSaving = false }
         .privacySensitive()
    }
}

private struct FrozenComparisonPanel:View {
    let report:EntityStream.Month
    @State private var cutoff=""
    var body:some View {
        DisclosureGroup("月中同比（上月同期）") {
            TextField("本月截止日 YYYY-MM-DD（含当日）",text:$cutoff)
            if let rows=try? report.comparison(cutoff) {
                ForEach(rows.indices,id:\.self) { i in Text(rows[i]).textSelection(.enabled) }
            } else if !cutoff.isEmpty { Text("请核对该版月份及截止日。") }
        }
    }
}

private struct FrozenTrendPanel:View {
    let title:String
    let slices:[EntityStream.Month.Slice]
    var body:some View {
        DisclosureGroup(title+" · 最小单位") {
            ForEach(slices,id:\.start) { part in
                let label=part.start==part.end ? part.start:part.start+" 至 "+part.end
                DisclosureGroup("\(label) · 收入 \(part.income) · 费用 \(part.expense)") {
                    if part.categories.isEmpty { Text("本段无收支") }
                    ForEach(part.categories.indices,id:\.self) { index in
                        Text(part.categories[index]).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

struct EntityMonthAmounts: View {
    let report: EntityStream.Month
    var body: some View {
        FrozenComparisonPanel(report:report)
        FrozenTrendPanel(title:"每日收支与分类依据",slices:report.daily)
        FrozenTrendPanel(title:"每周收支与分类依据",slices:report.weekly)
        if !report.eligible.isEmpty { FrozenCashTrial(report:report) }
        ForEach(report.savings.keys.sorted(),id:\.self) { key in
            if let item=report.savings[key] { Text("期末储蓄 · "+item.summary) }
        }
        if !report.positions.isEmpty {
            DisclosureGroup("期末持仓（单独估值，不重复计入净资产）") { Text(report.positions).textSelection(.enabled) }
        }
        if !report.allocations.isEmpty {
            DisclosureGroup("预算与应收依据") {
                ForEach(report.allocations.indices,id:\.self) { i in Text(report.allocations[i]).textSelection(.enabled) }
            }
        }
        if !report.claimSummary.isEmpty {
            DisclosureGroup("期末应收复核") { Text(report.claimSummary).textSelection(.enabled) }
        }
        ForEach(EntityStream.Month.Metric.allCases, id: \.self) { metric in
            if !report.available(metric) { Text(metric.rawValue+" · 期初未知，请先核对") }
            else { DisclosureGroup("\(metric.rawValue) \(report.amount(metric))") {
                let rows = report.contributions[metric] ?? []
                if rows.isEmpty { Text("没有非零分录") }
                ForEach(rows, id: \.id) { row in
                    Text("\(row.day) · \(row.amount)\n流水 \(row.id)\n操作 \(row.operation)")
                }
            } }
        }
    }
}

private struct EntityMonthPanel: View {
    let service: FinanceService
    let access: ImportSendAccess
    @State private var period = ""
    @State private var versions = [EntityStream.Month]()
    @State private var catchingUp=false
    @State private var draft: FinanceService.MonthPreview?
    @State private var errorText = ""
    @State private var busy = false
    @State private var generation = 0

    private func refresh(preview: Bool = false, ticket: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let token = generation, key = period
        versions = []
        errorText = ""
        if ticket == nil, let draft { await service.cancelMonth(draft.ticket) }
        draft = nil
        do {
            if let ticket { try await service.confirmMonth(ticket, access: access) }
            let history = try await service.browseSavedMonths(key, access: access)
            guard generation == token else { return }
            versions = history.versions
            catchingUp=history.catchingUp
            if catchingUp { errorText="正在同步，仅显示已核验的历史版本。"; return }
            if preview {
                let next = try await service.prepareMonth(key, access: access)
                guard generation == token else { await service.cancelMonth(next.ticket); return }
                draft = next
            }
        } catch {
            if generation == token { errorText = "无法生成新版，请核对月份、权限、重复版本和未决变更。" }
        }
    }

    private func summary(_ item: EntityStream.Month, version: Int) -> String {
        "第 \(version) 版 · 收入 \(item.totals.income) · 费用 \(item.totals.expense) · 结余 \(item.totals.surplus)"
    }

    var body: some View {
        Section("隔离月报 · 金额按最小单位") {
            TextField("年-月（YYYY-MM）", text: $period).disabled(busy || draft != nil)
                .onChange(of: period) { _ in versions = []; errorText = "" }
            if !errorText.isEmpty { Text(errorText) }
            if let draft {
                Text(summary(draft.month, version: draft.version))
                Button("确认留存本版") { Task { await refresh(ticket: draft.ticket) } }.frame(minHeight: 48)
                Button("取消留存") { Task { await refresh() } }.frame(minHeight: 48)
            } else {
                Button("读取历史版本") { Task { await refresh() } }.frame(minHeight: 48)
                Button("预览新版本") { Task { await refresh(preview: true) } }.frame(minHeight: 48)
            }
            ForEach(versions.indices, id: \.self) { index in
                let item = versions[index]
                let old = index == 0 ? nil : versions[index - 1]
                DisclosureGroup(summary(item, version: index + 1)) {
                    if !catchingUp { ProtectedMonthQuestionView(source:.live(service,access),report:item,version:index+1) }
                    EntityMonthAmounts(report: item)
                    ForEach(item.changes(from: old), id: \.self) { key in
                        Text(key + "\n" + (old?.rows[key]?.value ?? "无") + " → " + (item.rows[key]?.value ?? "已移出"))
                        if let operation = item.rows[key]?.operation { Text(operation).font(.caption) }
                    }
                }
            }
        }
        .disabled(busy)
        .onDisappear {
            generation += 1
            if let draft { Task { await service.cancelMonth(draft.ticket) } }
            draft = nil
            versions = []
        }
    }
}

struct SharedProofEditor:View {
    let request:((String,String?,Bool))->Void
    @State private var target=""
    @State private var document=""
    @State private var unlink=false
    var body:some View {
        DisclosureGroup("原件与流水关联") {
            Text("关联只记录摘要与版本。核验仅在本次读取时有效，不会上传原件。")
            Toggle("操作已有凭证关联",isOn:$unlink).onChange(of:unlink) { _ in target="" }
            TextField(unlink ? "关联编号" : "流水编号",text:$target).frame(minHeight:48)
            TextField("本机已导入的原件编号",text:$document).frame(minHeight:48)
            if unlink {
                Button("读取原件并核验") { request((target,document,true)) }.frame(minHeight:48)
            }
            Button(unlink ? "预览解绑" : "读取原件并预览关联") {
                request((target,unlink ? nil : document,false))
            }.frame(minHeight:48)
        }
    }
}

struct SharedRepaymentEditor:View {
    let preview:(([String],Bool))->Void
    @State private var correcting=false
    private let labels=["计划期 YYYY-MM","实际支付日 YYYY-MM-DD","付款资产账户","负债账户","已还本金","利息分类","利息","手续费分类","手续费"]
    @State private var fields=["","","","","","","0","","0"]
    var body:some View {
        DisclosureGroup("已付还款分录") {
            Text("按最小单位填写。利息或手续费为零时对应分类可空。仅记录已付款，不发起支付。")
            ForEach(labels.indices,id:\.self) { i in TextField(labels[i],text:$fields[i]).frame(minHeight:48) }
            Toggle("更正该期已付款，保留原贷款和付款账户",isOn:$correcting).frame(minHeight:48)
            Button(correcting ? "预览更正" : "预览本金和费用") { preview((fields,correcting)) }.frame(minHeight:48)
        }
    }
}

struct SharedSavingEditor:View {
    let preview: ([String])->Void
    @State private var account=""
    @State private var balance=""
    @State private var goals=""
    @State private var release=false
    var body:some View {
        DisclosureGroup("储蓄分配与释放") {
            TextField("资产账户代码",text:$account)
            Toggle("释放该账户全部预留",isOn:$release).frame(minHeight:48)
            if !release {
                Text("请核对余额。按代码排序填入全部目标，预留不增加资产。")
                TextField("已核对余额（最小单位）",text:$balance)
                TextField("例如 home=80,reserve=100",text:$goals)
            }
            Button("预览储蓄分配") {
                let entries=goals.components(separatedBy:",").map { $0.components(separatedBy:"=") }
                guard release || entries.allSatisfy({$0.count==2}) else { preview([]);return }
                preview(release ? [account,"0"] : [account,balance]+entries.flatMap { $0 })
            }.frame(minHeight:48)
        }
    }
}

struct SharedWatchEditor:View {
    let submit:([String])->Void
    @State private var market=""
    @State private var symbol=""
    @State private var unit="CNY"
    @State private var followed=true
    @State private var note=""
    @State private var quotes=""
    @State private var warning=""
    var body:some View {
        DisclosureGroup("自选与投资笔记") {
            TextField("市场代码（大写）",text:$market)
            TextField("标的代码（大写）",text:$symbol)
            Picker("报价币种",selection:$unit) {
                ForEach(["CNY","USD","EUR","HKD","JPY"],id:\.self) { Text($0).tag($0) }
            }
            Toggle("加入自选，关闭后仍保留观察记录",isOn:$followed)
            TextField("投资笔记",text:$note)
            Text("填写完整报价，每行按日期、最小单位价格、来源填写，用空格分隔。留空会清除本版报价。")
            TextEditor(text:$quotes).frame(minHeight:96)
            if !warning.isEmpty { Text(warning) }
            Button("预览完整记录") {
                var data=[market,symbol,unit,followed ? "on":"off",note]
                for line in quotes.split(whereSeparator:\.isNewline) {
                    let row=line.split(separator:" ",maxSplits:2).map(String.init)
                    guard row.count==3 else { warning="请逐行检查日期、价格和来源。";return }
                    data+=row
                }
                warning=""
                submit(data)
            }.frame(minHeight:48)
        }
    }
}

struct SharedScenarioEditor:View {
    let submit:([String])->Void
    @State private var code=""
    @State private var name=""
    @State private var unit="CNY"
    @State private var opening=""
    @State private var months=""
    @State private var rows=""
    @State private var verified=false
    @State private var warning=""
    var body:some View {
        DisclosureGroup("手工现金情景") {
            TextField("小写英文代码，沿用原代码可修订",text:$code)
            TextField("情景名称",text:$name)
            Picker("账本币种",selection:$unit) {
                ForEach(["CNY","USD","EUR","HKD","JPY"],id:\.self) { Text($0).tag($0) }
            }
            TextField("手工期初（最小单位）",text:$opening)
            TextField("月数 1–120",text:$months)
            Text("按月填写全部条目。每行空格分隔月份、编号（新增用 -）、类型、金额、状态。类型为 income / expense / repayment / extra / transfer / allocation，状态为 open / settled。留空清除条目。")
            TextEditor(text:$rows).frame(minHeight:96)
            Toggle("我已核对期初及条目，仅用于现金模拟",isOn:$verified)
            if !warning.isEmpty { Text(warning) }
            Button("预览完整情景") {
                guard verified else { return }
                var data=[code,name,unit,opening,"confirmed",months]
                for line in rows.split(whereSeparator:\.isNewline) {
                    var row=line.split(separator:" ").map(String.init)
                    guard row.count==5 else { warning="请核对条目格式。";return }
                    if row[1]=="-" { row[1]=financeID() }
                    data+=row
                }
                warning=""
                submit(data)
            }.disabled(!verified).frame(minHeight:48)
        }.onChange(of:[code,name,unit,opening,months,rows]) { _,_ in verified=false }
    }
}

struct SharedPositionEditor:View {
    let submit:([String])->Void
    @State private var account=""
    @State private var instrument=""
    @State private var scale="0"
    @State private var date=""
    @State private var action="buy"
    @State private var quantity=""
    @State private var gross=""
    @State private var fee="0"
    @State private var source="manual"
    var body:some View {
        DisclosureGroup("投资与报价复核") {
            Text("复核持仓，不执行交易或额外增加账本净资产。金额按最小单位。")
            TextField("资产账户代码",text:$account)
            TextField("标的代码（小写英文字母）",text:$instrument)
            TextField("数量精度 0 至 6",text:$scale)
            TextField("日期 YYYY-MM-DD",text:$date)
            Picker("类型",selection:$action) {
                Text("买入").tag("buy")
                Text("卖出").tag("sell")
                Text("股息").tag("dividend")
                Text("报价").tag("quote")
            }
            if action=="buy" || action=="sell" { TextField("数量（按精度填写整数）",text:$quantity) }
            TextField(action=="quote" ? "每整份报价" : "总额",text:$gross)
            if action != "quote" { TextField("费用",text:$fee) }
            TextField("来源代码（小写英文字母）",text:$source)
            Button("预览投资变化") {
                let n=action=="buy" || action=="sell" ? quantity : "0"
                submit([account,instrument,scale,date,action,n,gross,action=="quote" ? "0" : fee,source])
            }.frame(minHeight:48)
        }
    }
}

struct SharedDueEditor: View {
    let submit:([String])->Void
    @State private var series=""
    @State private var month=""
    @State private var day=""
    @State private var amount=""
    @State private var ref=""
    @State private var action=0
    var body:some View {
        DisclosureGroup("订阅期次与已付核对") {
            TextField("系列代码（小写英文字母）",text:$series)
            TextField("期月 YYYY-MM",text:$month)
            TextField("锚点日 1 至 31",text:$day)
            TextField("应付金额（最小单位）",text:$amount)
            Picker("操作",selection:$action) {
                Text("新增期次或解除匹配").tag(0)
                Text("跳过").tag(1)
                Text("延期").tag(2)
                Text("匹配支出").tag(3)
            }.onChange(of:action) { _ in ref="" }
            if action>=2 { TextField(action==2 ? "延期至 YYYY-MM-DD" : "已付流水编号",text:$ref) }
            Button("预览订阅变化") {
                let data=[series,month,day,amount,["open","skip","delay","paid"][action]]
                submit(action>=2 ? data+[ref] : data)
            }.frame(minHeight:48)
        }
    }
}

struct SharedClaimEditor: View {
    let submit: (String,[String]?) -> Void
    @State private var advance = ""
    @State private var payments = ""
    var body: some View {
        DisclosureGroup("垫付与回款关联") {
            Text("仅复核已有资产转账。请填写全部有效回款，未回款时留空。")
            TextField("垫付流水编号",text:$advance)
            TextField("回款流水编号，用英文逗号分隔",text:$payments)
            Button("预览应收变化") {
                submit(advance,payments.isEmpty ? [] : payments.components(separatedBy:","))
            }.frame(minHeight:48)
            Button("预览解除关联") { submit(advance,nil) }.frame(minHeight:48)
        }.privacySensitive().onDisappear { advance = ""; payments = "" }
    }
}

struct ChartRenameInput:View {
    let preview:(String)->Void
    @State private var text=""
    var body:some View {
        DisclosureGroup("同时更名账户与分类") {
            Text("每行填写已开放的科目代码、英文逗号和新名称，共 2 至 64 行。科目代码和原流水不变。")
            TextField("bank,工资卡\nfood,餐费",text:$text,axis:.vertical)
                .lineLimit(3...10).privacySensitive()
            Button("预览全部名称变化") { preview(text) }.frame(minHeight:48)
        }.onDisappear { text="" }
    }
}

struct LinkedBudgetInput:View {
    let preview:(String)->Void
    @State private var text=""
    var body:some View {
        DisclosureGroup("成组修订已有预算") {
            Text("每行一份，共 2 至 64 份。依次填范围、首月、结转（positive 或 none）、阈值、各月额度（最小单位）。")
            TextField("*,2024-02,positive,80,210,200\nfood,2024-02,none,75,110",text:$text,axis:.vertical)
                .lineLimit(3...10).privacySensitive()
            Button("预览全部预算变化") { preview(text) }.frame(minHeight:48)
        }.onDisappear { text="" }
    }
}

private struct SharedBudgetEditor: View {
    let ledger: EntityLedger
    let preview: ([String],String) -> Void
    @State private var cancel=""
    @State private var scope = "*"
    @State private var month = ""
    @State private var threshold = "80"
    @State private var carry = false
    @State private var amounts = ""

    var body: some View {
        DisclosureGroup("总额和分类预算 · 最小单位") {
            if !ledger.budgets.isEmpty { Text(ledger.budgetSummary) }
            Picker("范围", selection: $scope) {
                Text("总额").tag("*")
                ForEach(ledger.names.keys.sorted(), id: \.self) { key in
                    if ledger.ledger.accounts[key] == .expense && !ledger.archived.contains(key) {
                        Text(ledger.names[key] ?? key).tag(key)
                    }
                }
            }
            TextField("首月 YYYY-MM", text: $month)
            TextField("阈值百分比（1 至 100）", text: $threshold)
            Toggle("仅结转上月正余额", isOn: $carry)
            TextField("每月限额，用英文逗号分隔", text: $amounts)
            TextField("同时撤销的消费编号（英文逗号分隔，最多 63 笔，可留空）",text:$cancel)
            Button("预览各期预算") {
                let fields = [scope,month,carry ? "positive" : "none",threshold]
                preview(fields + amounts.components(separatedBy: ","),cancel)
            }.frame(minHeight: 48)
        }
    }
}

struct EntityReviewPage: View {
    var inbox:SyntheticInboxAccess? = nil
    @State private var cursorText=""
    @State private var receipt:FinanceService.InboxReview?

    private func reviewInbox(_ grant:SyntheticInboxAccess,repair:Bool) async {
        guard !busy,transfer==nil,receipt==nil else { return }
        let token=generation
        busy=true
        defer { busy=false }
        do {
            let cursor=Int64(cursorText)
            if repair && (cursor == nil || cursor.map({ String($0) }) != cursorText) { throw FinanceError.invalid }
            let next=try await service.reviewInbox(grant,repair:repair ? cursor:nil)
            guard token==generation else { await service.cancelInbox(next.ticket);return }
            receipt=next
            status=""
        } catch { if generation==token { status="请核对会话、授权和已接收的游标。" } }
    }

    private func cancelInbox() {
        guard let receipt else { return }
        transfer?.cancel()
        transfer=nil
        Task { await service.cancelInbox(receipt.ticket) }
        self.receipt=nil
    }

    private func receive(_ review:FinanceService.InboxReview) {
        guard let inbox,transfer==nil,receipt?.ticket==review.ticket else { return }
        transfer=Task {
            let result:String
            do { result=try await service.confirmInbox(review.ticket,access:inbox) }
            catch { result="收件或核验中断，请重新检查授权和进度。" }
            guard !Task.isCancelled,receipt?.ticket==review.ticket else { return }
            status=result
            receipt=nil
            transfer=nil
            cursorText=""
            view=nil
            selected.removeAll()
        }
    }

    @ViewBuilder private var inboxControls:some View {
        if let inbox,notice==nil,pendingBatch==nil,preview==nil,receipt==nil {
            Section("隔离收件") {
                Button("预览接收下一页") { Task { await reviewInbox(inbox,repair:false) } }.frame(minHeight:48)
                if inbox.repair != nil {
                    TextField("需补送的已收游标",text:$cursorText)
                    Button("核对补件范围") { Task { await reviewInbox(inbox,repair:true) } }.frame(minHeight:48)
                }
            }
        }
    }
    var transport: SyntheticFinancePull? = nil
    var delivery: SyntheticFinancePull? = nil
    @State private var pendingBatch:FinanceService.EntityDeliveryReview?

    private func openDelivery() async {
        guard !busy,delivery != nil,pendingBatch==nil else { return }
        busy=true
        let token=generation
        defer { busy=false }
        do {
            let batch=try await service.reviewEntityDelivery(limit:20,access:access)
            guard generation==token else { await service.cancelEntityDelivery(batch.ticket);return }
            pendingBatch=batch
            status=""
        } catch { if generation==token { status="请核对待发队列、争议和会话后再复核。" } }
    }

    private func stopDelivery() {
        guard let pendingBatch else { return }
        transfer?.cancel()
        transfer=nil
        Task { await service.cancelEntityDelivery(pendingBatch.ticket) }
        self.pendingBatch=nil
    }

    private func sendBatch(_ review:FinanceService.EntityDeliveryReview) {
        guard let delivery,transfer==nil,pendingBatch?.ticket==review.ticket else { return }
        transfer=Task {
            do {
                let count=try await service.deliverReviewed(review.ticket,access:access,transport:delivery)
                guard !Task.isCancelled,pendingBatch?.ticket==review.ticket else { return }
                status="已核对 \(count) 条回声，请重新核验剩余队列。"
            } catch {
                guard !Task.isCancelled,pendingBatch?.ticket==review.ticket else { return }
                status="传输中断，请重新复核。重试时会先查询原回执。"
            }
            transfer=nil
            pendingBatch=nil
            view=nil
            selected.removeAll()
        }
    }
    @State private var notice:FinanceService.PartReview?
    @State private var transfer:Task<Void,Never>?

    private func previewNotice(_ packet:FinanceRecord,_ displayed:EntityStream) async {
        guard !busy,notice==nil,transfer==nil,transport != nil else { return }
        busy=true
        let token=generation
        defer { busy=false }
        do {
            let draft=try await service.prepareNotice(packet,displayed:displayed,access:access)
            guard generation==token else { await service.cancelPartReview(ticket:draft.ticket);return }
            status=""
            notice=draft
        } catch { if generation==token { status="公告或会话已变化，请重新核验。" } }
    }

    private func cancelNotice() {
        transfer?.cancel()
        transfer=nil
        if let notice { Task { await service.cancelPartReview(ticket:notice.ticket) } }
        notice=nil
    }

    private func download(_ review:FinanceService.PartReview) {
        guard let transport,transfer==nil,notice?.ticket==review.ticket else { return }
        transfer=Task {
            do {
                try Task.checkCancellation()
                try await service.confirmPartTransfer(review.ticket,transport:transport)
                guard !Task.isCancelled,notice?.ticket==review.ticket else { return }
                status="原件已完整核验并保存在本机。"
            } catch {
                guard !Task.isCancelled,notice?.ticket==review.ticket else { return }
                status="补取未完成。请重新核验后复查缺块。"
            }
            transfer=nil
            notice=nil
        }
    }
    let service: FinanceService
    let access: ImportSendAccess
    @State private var view: EntityStream?
    @State private var preview: FinanceService.EntityPreview?
    @State private var status = ""
    @State private var correction = ""
    @State private var selected = [String:String]()
    @State private var input = EntityEntry()
    @State private var paired = false
    @State private var partners=[EntityEntry(kind:.amend)]

    private func resetPair() {
        paired=false
        partners=[EntityEntry(kind:.amend)]
    }
    @State private var busy = false
    @State private var generation = 0

    private func perform(_ operation: String? = nil, ticket: String? = nil, refund: String? = nil,
                         group: ImportSourceReview.Group? = nil, selected: String = "", entry: EntityEntry? = nil, choices: [String:String]? = nil, budget: [String]? = nil,plans:String?=nil,names:String?=nil,voidExpense:String = "", claim:(String,[String]?)? = nil,due:[String]? = nil,watch:[String]? = nil,scenario:[String]? = nil,position:[String]? = nil,saving:[String]? = nil,repayment:([String],Bool)? = nil,attachment:(String,String?,Bool)? = nil) async {
        guard !busy else { return }
        let token = generation
        busy = true
        defer { busy = false }
        if ticket == nil, let old = preview { await service.cancelEntity(old.ticket) }
        preview = nil
        do {
            if let ticket { _ = try await service.confirmEntity(ticket, access: access) }
            if let refund, let parent = view?.values[refund]?.operation {
                let result = try await service.prepareRefundCorrection(id: refund, parent: parent, minor: correction, access: access)
                guard token == generation else { return }
                let subtotal = try EntityLedger(result.after, isolatedSubtotal: true)
                preview = result
                correction = ""
                status = "请核对退款变化。变更后隔离费用 \(subtotal.ledger.currency.display(subtotal.totals.expense))，仍排除 \(subtotal.excluded.count) 笔。"
            } else if let (id,document,verify)=attachment,let view {
                if verify,let document {
                    try await service.verifySharedProof(id,document:document,access:access,displayed:view)
                    guard token==generation else { return }
                    status="本次读取的原件与凭证、流水版本相符。"
                } else {
                    let draft=try await service.prepareSharedProof(id,document:document,access:access,displayed:view)
                    guard token==generation else { await service.cancelEntity(draft.ticket); return }
                    preview=draft
                    status="请核对原件、流水与版本。解绑会保留原件。"
                }
            } else if let repayment,let view {
                let draft=try await service.prepareSharedRepayment(repayment.0,correcting:repayment.1,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status=(repayment.1 ? "更正已付款。":"新增记录。")+"请核对本金、利息和手续费。只记录已付款，不执行支付。"
            } else if let saving,let view {
                let draft=try await service.prepareSharedSaving(saving,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请核对整组预留。确认后仅写入隔离待发区，不转账。"
            } else if let watch,let view {
                let draft=try await service.prepareSharedWatch(watch,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请核对完整自选记录。报价不计入持仓及净资产。"
            } else if let scenario,let view {
                let draft=try await service.prepareSharedScenario(scenario,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请核对手工情景。划转、分配和已结条目不改变预测余额。"
            } else if let position,let view {
                let draft=try await service.prepareSharedPosition(position,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请核对投资记录。仅写入隔离待发区，不执行交易。"
            } else if let due,let view {
                let draft=try await service.prepareSharedDue(due,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="仅关联已有流水，不执行付款。请核对订阅变化。"
            } else if let (id,payments) = claim, let view {
                let draft = try await service.prepareSharedClaim(id,payments:payments,access:access,displayed:view)
                guard token == generation else { await service.cancelEntity(draft.ticket); return }
                preview = draft
                status = "核对垫付与回款，关联不增加收支。确认后仅进入隔离待发区。"
            } else if let names,let view {
                let draft=try await service.prepareSharedBudget([],names:names,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请逐项核对原名和新名称，确认后整组进入隔离待发区。"
            } else if let plans,let view {
                let draft=try await service.prepareSharedBudget([],plans:plans,access:access,displayed:view)
                guard token==generation else { await service.cancelEntity(draft.ticket); return }
                preview=draft
                status="请逐份核对旧预算和新额度，确认后整组进入隔离待发区。"
            } else if let budget, let view {
                let draft = try await service.prepareSharedBudget(budget,cancel:voidExpense, access: access, displayed: view)
                guard token == generation else { await service.cancelEntity(draft.ticket); return }
                preview = draft
                status = "请核对各月预算及结转。确认后仅进入隔离待发区。"
            } else if let entry {
                let draft: FinanceService.EntityPreview
                if paired && entry.kind == .amend {
                    guard let view else { throw FinanceError.stale }
                    draft = try await service.prepareSharedCorrections([entry]+partners,access:access,displayed:view)
                } else {
                    draft = try await service.prepareSharedEntry(entry, access: access, displayed: view)
                }
                resetPair()
                guard token == generation else { await service.cancelEntity(draft.ticket); return }
                let ledger = try EntityLedger(draft.after)
                let currency = ledger.ledger.currency
                input = EntityEntry()
                preview = draft
                status = "隔离预览 · 收入 \(currency.display(ledger.totals.income)) · 费用 \(currency.display(ledger.totals.expense))。确认后仅进入隔离待发区。"
            } else if let group {
                let result = try await service.prepareSharedSource(group, selected: selected, access: access)
                guard token == generation, let imports = result.after.verifiedImports else { return }
                let amount = try imports.reviewedTotal(result.after)
                preview = result
                status = "确认后导入复核额 \(amount) 分。不会计入当前账本。"
            } else if let choices, let view {
                let result = try await service.prepareCombined(choices, displayed: view, access: access)
                guard token == generation else { await service.cancelEntity(result.ticket); return }
                preview = result
                status = "请核对关联项目的全部版本。确认后将一并保存。"
            } else if let operation {
                let result = try await service.prepareEntityChoice(operation, access: access)
                guard token == generation else { return }
                preview = result
                status = "请核对下列全部变动。确认后仅写入隔离待发区。"
            } else {
                let result = try await service.inspectEntities(access)
                guard token == generation else { return }
                self.selected.removeAll()
                view = result
                status = ticket == nil ? "" : "选择已保存，未覆盖当前账本。"
            }
        } catch {
            view = nil
            status = "授权失效或版本变化，请重新核对。"
        }
    }

    @ViewBuilder
    private func groupedOptions(_ view: EntityStream) -> some View {
        ForEach(view.options.keys.sorted(), id: \.self) { id in
            let linked = view.linked(id)
            Section("对象 " + id) {
                ForEach(view.heads[id] ?? [], id: \.self) { op in
                    if let item = view.options[id]?[op] {
                        Text(view.choiceDetail(id,candidate:item))
                        Button((selected[id] == op ? "已选 " : "选择此项 ") + op) {
                            selected[id] = op
                        }.frame(minHeight: 48)
                        if linked.allSatisfy({ view.options[$0]?[op] != nil }) {
                            Button("预览整组 " + op) {
                                let choice = Dictionary(uniqueKeysWithValues: linked.map { ($0,op) })
                                Task { await perform(choices: choice) }
                            }.frame(minHeight: 48)
                        }
                    }
                }
                if id == linked.sorted().last && linked.count > 1 {
                    Button("一起预览所选的 \(linked.count) 项") {
                        let choice = selected.filter { linked.contains($0.key) }
                        Task { await perform(choices: choice) }
                    }.disabled(!linked.isSubset(of: Set(selected.keys))).frame(minHeight: 48)
                }
            }
        }
    }

    var body: some View {
        List {
            Text("独立核对，不修改当前账本。")
            if !status.isEmpty { Text(status) }
            inboxControls
            if receipt==nil && preview==nil && view==nil { EntityMonthPanel(service:service,access:access) }
            if let receipt {
                Text(receipt.detail)
                Button("确认本次隔离传输") { receive(receipt) }.disabled(transfer != nil).frame(minHeight:48)
                Button("取消本次传输") { cancelInbox() }.frame(minHeight:48)
            } else if let pendingBatch {
                Text("仅向隔离测试端查回或补送 \(pendingBatch.records.count) 件密文。另外 \(pendingBatch.remaining) 件不在本次授权内。")
                ForEach(pendingBatch.records,id:\.self) { id in Text(id).textSelection(.enabled) }
                Button("确认查回并补送") { sendBatch(pendingBatch) }.disabled(transfer != nil).frame(minHeight:48)
                Button("取消本次授权") { stopDelivery() }.frame(minHeight:48)
            } else if let notice {
                Text("原件 \(notice.document) · 共 \(notice.total) 块，需补 \(notice.missing.count) 块。")
                Text("仅请求缺少的密文块，完整核验后保存在本机。取消后保留已验证的密文进度。")
                Button("确认补取") { download(notice) }.disabled(transfer != nil).frame(minHeight:48)
                Button("取消补取") { cancelNotice() }.frame(minHeight:48)
            } else if let preview {
                if let subtotal = try? EntityLedger(preview.after,isolatedSubtotal:true), !subtotal.excluded.isEmpty {
                    Text("仍有超额退款，费用小计 \(subtotal.totals.expense)，暂不生成完整月报。")
                    ForEach(subtotal.excluded.keys.sorted(),id:\.self) { id in
                        Text("\(id) · 排除 \(subtotal.excluded[id] ?? 0)")
                    }
                }
                if let updated = try? EntityLedger(preview.after), let old = try? EntityLedger(preview.before),
                   old.claimSummary != updated.claimSummary {
                    Text("原应收\n" + old.claimSummary + "\n新应收\n" + updated.claimSummary)
                }
                if let updated=try? EntityLedger(preview.after),!updated.proofs.isEmpty { Text("凭证关联\n"+updated.proofSummary) }
                if let updated=try? EntityLedger(preview.after),!updated.savings.isEmpty {
                    if let old=try? EntityLedger(preview.before) { Text("原分配\n"+old.savingSummary) }
                    Text("新分配\n"+updated.savingSummary)
                }
                if let updated=try? EntityLedger(preview.after),!updated.positions.isEmpty {
                    if let old=try? EntityLedger(preview.before) { Text("原持仓\n"+old.positionSummary) }
                    Text("新持仓\n"+updated.positionSummary)
                }
                if let updated=try? EntityLedger(preview.after),!updated.dues.isEmpty {
                    if let old=try? EntityLedger(preview.before) { Text("原订阅\n"+old.dueSummary) }
                    Text("新订阅\n"+updated.dueSummary)
                }
                if let ledger = try? EntityLedger(preview.after), !ledger.budgets.isEmpty {
                    if let prior = try? EntityLedger(preview.before), !prior.budgets.isEmpty {
                        Text("原各期（最小单位）\n" + prior.budgetSummary)
                    }
                    Text("变更后各期（最小单位）\n" + ledger.budgetSummary)
                }
                ForEach(preview.after.values.keys.sorted(), id: \.self) { id in
                    if let item = preview.after.values[id], item != preview.before.values[id] {
                        if let previous = preview.before.values[id] { Text(id + " · 原版本 " + previous.operation); Text("原值 " + previous.value) }
                        Text("\(id) · \(item.kind)\n\(item.value)")
                    }
                }
                Button("确认整组选择") { Task { await perform(ticket: preview.ticket) } }.frame(minHeight: 48)
                Button("取消") { Task { await perform() } }.frame(minHeight: 48)
            } else if let view {
                EntityAuditPanel { id,page in
                    try await service.inspectEntities(access).auditPage(id,page)
                }
                EntityMonthPanel(service: service, access: access)
                Text("争议 \(view.conflicts.count) 项，等待前置 \(view.waiting.count) 项")
                if delivery != nil {
                    Button("复核待发密文") { Task { await openDelivery() } }
                        .disabled(!view.conflicts.isEmpty || !view.waiting.isEmpty).frame(minHeight:48)
                }
                if !view.originalOffers.isEmpty {
                    DisclosureGroup("已核验原件公告 \(view.originalOffers.count) 件 · 不自动下载") {
                        ForEach(view.originalOffers.keys.sorted(),id:\.self) { id in
                            Text("原件 "+id).textSelection(.enabled)
                            if transport != nil,let packet=view.originalOffers[id] {
                                Button("预览补取原件") { Task { await previewNotice(packet,view) } }.frame(minHeight:48)
                            }
                        }
                    }
                }
                if view.waiting.isEmpty && view.conflicts.isEmpty {
                    Section("独立录入") {
                        if view.values.values.allSatisfy({ $0.kind == "source" }) {
                            Button("预览建立银行、现金、餐饮和工资科目") {
                                Task { await perform(entry: EntityEntry(kind: .setup)) }
                            }.frame(minHeight: 48)
                        } else if let ledger = try? EntityLedger(view) {
                            Text(ledger.names.keys.sorted().map { "\($0) · \(ledger.names[$0] ?? "")" }.joined(separator: "，"))
                            ForEach(ledger.mappings.keys.sorted(), id: \.self) { code in Text("来源 \(code) → \(ledger.mappings[code] ?? "")") }
                            ForEach(ledger.rules.keys.sorted(), id: \.self) { code in Text("规则 \(code) → \(ledger.rules[code] ?? "")") }
                            if !ledger.claimSummary.isEmpty { Text(ledger.claimSummary) }
                            if !ledger.dues.isEmpty { Text(ledger.dueSummary).textSelection(.enabled) }
                            if !ledger.watches.isEmpty { Text(ledger.watchSummary).textSelection(.enabled) }
                            if !ledger.scenarios.isEmpty { Text(ledger.scenarioSummary).textSelection(.enabled) }
                            if !ledger.positions.isEmpty { Text(ledger.positionSummary).textSelection(.enabled) }
                            if !ledger.savings.isEmpty { Text(ledger.savingSummary) }
                            if !ledger.proofs.isEmpty { Text(ledger.proofSummary) }
                            SharedProofEditor { data in Task { await perform(attachment:data) } }
                            SharedRepaymentEditor { data in Task { await perform(repayment:data) } }
                SharedSavingEditor { data in Task { await perform(saving:data) } }
                            SharedWatchEditor { data in Task { await perform(watch:data) } }
                            SharedScenarioEditor { data in Task { await perform(scenario:data) } }
                            SharedPositionEditor { data in Task { await perform(position:data) } }
                            SharedDueEditor { data in Task { await perform(due:data) } }
                            SharedClaimEditor { id,payments in Task { await perform(claim:(id,payments)) } }
                            ChartRenameInput { raw in Task { await perform(names:raw) } }
                            LinkedBudgetInput { raw in Task { await perform(plans:raw) } }
                            SharedBudgetEditor(ledger: ledger) { fields,id in Task { await perform(budget: fields,voidExpense:id) } }
                            Picker("类型", selection: $input.kind) {
                                ForEach(EntityEntry.Kind.allCases.filter { $0 != .setup }, id: \.self) { Text($0.rawValue).tag($0) }
                            }.onChange(of: input.kind) { _,new in resetPair(); input = EntityEntry(kind: new) }
                            if input.kind == .amend || input.kind == .void {
                                Picker("流水", selection: $input.original) {
                                    Text("请选择").tag("")
                                    ForEach(ledger.ledger.transactions) { tx in
                                        Text(tx.business_date + " · " + tx.id.suffix(8)).tag(tx.id)
                                    }
                                }
                                if let item = view.values[input.original] { Text(item.value) }
                                if input.kind == .amend {
                                    TextField("成组或改分类时填完整金额，如 food=40 或 food=31,fees=9", text: $input.other)
                                    TextField("新总额（最小单位）", text: $input.minor)
                                    Toggle("成组更正普通或拆分支出",isOn:$paired)
                                    if paired {
                                        SplitCorrectionRows(graph:view,primary:input.original,rows:$partners)
                                    }
                                }
                            } else if input.kind.maintenance {
                                TextField(input.kind.role == nil ? "来源或商户标识" : "代码（已有代码将修改）", text: $input.funding)
                                TextField(input.kind.role == nil ? "目标代码" : "显示名称", text: $input.other)
                                if input.kind.role != nil { Toggle("归档已有科目或分类", isOn: $input.archived) }
                            } else {
                            TextField("业务日期 YYYY-MM-DD", text: $input.date)
                            TextField("资金科目代码，转账填转出方", text: $input.funding)
                            TextField("分类或转入科目代码", text: $input.other)
                            if input.kind == .expense { Text("拆分时填 2 至 16 项，如 food=30,fees=8。下方金额填合计 38，均用最小单位。") }
                            TextField("金额（最小单位）", text: $input.minor)
                            if input.kind == .refund {
                                Picker("原单", selection: $input.original) {
                                    Text("请选择").tag("")
                                    ForEach(ledger.ledger.transactions.filter { row in
                                        row.original_tx_id == nil && row.entries.contains { ledger.ledger.accounts[$0.account] == .expense }
                                    }) { tx in
                                        Text(tx.business_date + " · " + tx.id.suffix(8)).tag(tx.id)
                                    }
                                }
                            }
                            }
                            Button("预览录入") { Task { await perform(entry: input) } }.frame(minHeight: 48)
                        }
                    }
                }
                if let imports = view.verifiedImports, view.waiting.isEmpty, let amount = try? imports.reviewedTotal(view) {
                    Text("已验证导入复核额 \(amount) 分，未计入当前账本。")
                    ForEach(imports.groups.filter { !$0.disputed.isEmpty }, id: \.source) { group in
                        Section("来源 " + group.source.suffix(8)) {
                            ForEach(group.disputed, id: \.operation) { member in
                                Button("\(member.day) · \(member.expense) / \(member.funding) · \(member.amount) 分") {
                                    Task { await perform(group: group, selected: member.operation) }
                                }.frame(minHeight: 48)
                            }
                            if let key = try? SourceRevision.entity(group.source), let prior = view.values[key],
                               let choice = try? SourceRevision(prior.value, id: key),
                               choice.members == group.disputed, !choice.selected.isEmpty {
                                Button("预览撤回选择") { Task { await perform(group: group) } }.frame(minHeight: 48)
                            }
                        }
                    }
                }
                if let result = try? EntityLedger(view, isolatedSubtotal: true) {
                    if !result.excluded.isEmpty {
                        Text("以下仅为排除争议退款后的小计")
                        TextField("输入较小的最小单位金额，撤销填 0", text: $correction)
                        ForEach(result.excluded.keys.sorted(), id: \.self) { id in
                            Text("\(id.suffix(8)) 排除 \(result.ledger.currency.display(result.excluded[id] ?? 0))")
                            Button("预览更正或撤销 " + String(id.suffix(8))) {
                                Task { await perform(refund: id) }
                            }.disabled(correction.isEmpty).frame(minHeight: 48)
                        }
                    }
                    let totals = result.totals, unit = result.ledger.currency
                    Text("\(unit.rawValue) · 收入 \(unit.display(totals.income)) · 费用 \(unit.display(totals.expense))")
                    if let net = totals.netAssets { Text("净资产 \(unit.display(net))") }
                }
                if view.options.count>24 {
                    LinkedDecisionReview(graph:view,restored:false,selected:$selected) { group in
                        let choice=selected.filter { group.contains($0.key) }
                        Task { await perform(choices:choice) }
                    }
                } else { groupedOptions(view) }
            }
            if receipt==nil && notice==nil && pendingBatch==nil { Button("重新核验") { Task { await perform() } }.frame(minHeight: 48) }
        }.disabled(busy).task { await perform() }.onDisappear {
            cancelInbox()
            cursorText=""
            stopDelivery()
            cancelNotice()
            generation += 1
            selected.removeAll()
            input = EntityEntry()
            resetPair()
            if let preview { Task { await service.cancelEntity(preview.ticket) } }
            correction = ""
            preview = nil
            view = nil
            status = ""
        }
    }
}
#endif
