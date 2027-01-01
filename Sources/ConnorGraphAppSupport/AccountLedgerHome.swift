import SwiftUI
import Observation
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
import UIKit
import AVFoundation
#endif

func ledgerHomeMessage(_ raw: String) -> String {
    raw.trimmingCharacters(in:.whitespacesAndNewlines)
        .replacingOccurrences(of:"。$",with:"",options:.regularExpression)
        .replacingOccurrences(of:#"^(?:请\s*)?(?:帮我记一笔|帮我记账|帮我记|记一笔|记账)\s*[：:,，]?\s*"#,with:"",options:.regularExpression)
        .replacingOccurrences(of:#"^今天\s*"#,with:"",options:.regularExpression)
        .replacingOccurrences(of:#"([一-龥])\s*(?:花了|支付了|付了|用了)\s*([0-9])"#,with:"$1$2",options:.regularExpression)
        .replacingOccurrences(of:#"([0-9])\s*(?:块钱|块|元)"#,with:"$1元",options:.regularExpression)
}

func ledgerHomeItems(_ message:String) -> [(label:String,amount:String)]? {
    var items:[(label:String,amount:String)] = []
    for part in message.components(separatedBy:CharacterSet(charactersIn:"，、,\n")) {
        guard items.count < 12,
              let match = part.trimmingCharacters(in:.whitespacesAndNewlines)
                .wholeMatch(of: /([一-龥]{1,20})\s*([0-9]+(?:\.[0-9]{1,2})?)\s*元?/) else { return nil }
        items.append((String(match.1),String(match.2)))
    }
    return items
}

func ledgerHomeCorrection(_ message:String,labels:[String]) -> (index:Int,amount:String)? {
    guard let edit = message.wholeMatch(of: /([一-龥]+?)\s*改[成为]\s*([0-9]+(?:\.[0-9]{1,2})?)\s*元?/),
          let index = labels.firstIndex(of:String(edit.1)),
          index == labels.lastIndex(of:String(edit.1)) else { return nil }
    return (index,String(edit.2))
}

@MainActor @Observable final class LedgerHomeSession {
    var lines: [HomeLine] = []
    var input = ""
    var request = UUID().uuidString
    var date = ""
    var receipt: [[String: ConnorJSONValue]] = []
    var busy = false
    var message = ""
    var privateInputPending = false
    var restoreFailed = false
    var reviewing = false
    var analyzing = false
    var weekdays = false
    var offset = 0
    var masked = false
    var questions:[String] = []
    var snapshot:HomeLocalState {
        HomeLocalState(lines:lines,input:input,request:request,date:date,receipt:receipt,questions:questions,masked:masked)
    }
    func restore(_ saved:HomeLocalState) {
        lines = saved.lines; input = saved.input; request = saved.request
        date = saved.date; receipt = saved.receipt; questions = saved.questions; masked = saved.masked
    }

    func clearDraft() {
        lines = []
        request = UUID().uuidString
        reviewing = false
        input = ""
        message = ""
    }
}

private struct HomeMovement: Identifiable, Sendable {
    var id: String
    var day: String
    var label: String
    var amount: Decimal
    var weekday: Bool
}

private struct LedgerPeriod: Sendable {
    var start = ""
    var end = ""
    var previousStart = ""
    var previousEnd = ""
    var summary: HomeRow = [:]
    var budget: HomeRow = [:]
    var recent: [HomeMovement] = []
    var expenses: [HomeMovement] = []
    var sourceKinds: [String:Set<String>] = [:]
    var transactions: [HomeRow] = []

    static func load(service: AccountLedgerService, book: String, zone: String, offset: Int, owner: String) throws -> Self {
        try service.store.inContext(expected: owner) {
            try service.store.transaction {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: zone) ?? .current
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = calendar
                formatter.timeZone = calendar.timeZone
                formatter.dateFormat = "yyyy-MM-dd"
                let now = Date()
                let first = calendar.dateInterval(of: .month, for: now)!.start
                let start = calendar.date(byAdding: .month,value: offset,to: first)!
                let until = calendar.date(byAdding: .month,value: 1,to: start)!
                let end = offset == 0 ? now : calendar.date(byAdding: .day,value: -1,to: until)!
                let prior = calendar.date(byAdding: .month,value: -1,to: start)!
                let priorEnd = calendar.date(byAdding: .month,value: -1,to: end)!
                let format: (Date) -> String = { formatter.string(from:$0) }
                var result = Self(start: format(start),end: format(end),previousStart: format(prior),previousEnd: format(priorEnd))
                result.summary = try service.summary(bookID: book,from: result.start,toExclusive: format(until))
                let both = try service.summary(bookID: book,from: result.previousStart,toExclusive: format(until))
                var excluded = Set<String>()
                if case .array(let ids)? = both["pendingTransactionIds"] {
                    for case .string(let id) in ids { excluded.insert(id) }
                }
                let plans = try service.budgets(bookID: book,limit: 200)
                if case .array(let list)? = plans["rows"] {
                    for case .object(let plan) in list where ledgerHomeField(plan,"scope") == "total" && ledgerHomeField(plan,"fromDate") == result.start && ledgerHomeField(plan,"toExclusive") == format(until) {
                        result.budget = try service.budgetPreview(bookID: book,id: ledgerHomeField(plan,"id"),limit: 1)
                        break
                    }
                }
                let accounts = try service.store.list(collection: "finance_accounts",bookID: book)
                var categories: [String:String] = [:]
                for row in accounts where ledgerHomeField(row,"accountType") == "expense" { categories[ledgerHomeField(row,"id")] = ledgerHomeField(row,"name") }
                for source in try service.store.list(collection:"finance_sources",bookID:book) {
                    let kind = ledgerHomeField(source,"kind")
                    if kind == "csv_binding" || kind == "external_identity" {
                        result.sourceKinds[ledgerHomeField(source,"transactionId"),default:[]].insert(kind)
                    }
                }
                result.transactions = try service.store.list(collection:"finance_transactions",bookID:book)
                let rows = result.transactions.filter {
                    let day = ledgerHomeField($0,"businessDate")
                    return $0["voided"] != .bool(true) && !excluded.contains(ledgerHomeField($0,"id")) && day >= result.previousStart && day <= result.end
                }.sorted { ledgerHomeField($0,"businessDate")+ledgerHomeField($0,"recordedAt") > ledgerHomeField($1,"businessDate")+ledgerHomeField($1,"recordedAt") }
                for tx in rows {
                    let day = ledgerHomeField(tx,"businessDate")
                    guard let date = formatter.date(from: day) else { continue }
                    let note = ledgerHomeField(tx,"note")
                    let entries = ledgerHomeEntries(tx)
                    let id = ledgerHomeField(tx,"id")
                    let weekday = !calendar.isDateInWeekend(date)
                    if day >= result.start, result.recent.count < 3,
                       let amount = entries.compactMap({ Decimal(string: ledgerHomeField($0,"amountMinor")) }).first(where: { $0 > 0 }) {
                        let kind = ledgerHomeField(tx,"kind")
                        let title = ["expense":"支出","income":"收入","refund":"退款","transfer":"转账"][kind] ?? kind
                        result.recent.append(HomeMovement(id:id,day:day,label:note.isEmpty ? title : note,amount:kind == "expense" ? -amount : amount,weekday:weekday))
                    }
                    for entry in entries {
                        guard let category = categories[ledgerHomeField(entry,"accountId")],let amount = Decimal(string: ledgerHomeField(entry,"amountMinor")) else { continue }
                        let label = (category == "其他支出" || note == "打车") && !note.isEmpty ? note : category
                        result.expenses.append(HomeMovement(id:id,day:day,label:label,amount:amount,weekday:weekday))
                    }
                }
                return result
            }
        }
    }
}

@MainActor struct AccountLedgerHome: View {
    let model: AccountLedgerFeatureModel
    @Bindable var session: LedgerHomeSession
    let book: String
    let owner: String
    let source: (any LedgerVoiceSource)?
    @State private var activeVoice:(any LedgerVoiceSource)?
    @State private var selecting = false
    @State private var reading = false
    @Environment(\.scenePhase) private var phase
    #if os(iOS)
    @State private var photo:PhotosPickerItem?
    @State private var camera = false
    #endif
    let yellow: Color
    let surface: Color
    let onAccent: Color
    let onExit: (() -> Void)?
    @State private var period = LedgerPeriod()
    @State private var checked: Set<UUID> = []
    @State private var previous = false
    @State private var advanced = false
    @State private var dialogueInput = ""
    @State private var responseID = UUID()
    @State private var amountOrder = false
    @State private var detail: String?
    @State private var ready = false
    @State private var loadFailed = false
    private var zone: String { ledgerHomeField(model.selectedBook,"timeZone").isEmpty ? TimeZone.current.identifier : ledgerHomeField(model.selectedBook,"timeZone") }
    private var currency: String { book.isEmpty ? "CNY" : model.currency }
    private var valid: Bool { model.runtime.contextStamp == owner && (model.selectedBookID ?? "") == book }
    private var funding: [HomeRow] {
        model.accounts.filter { ["asset","liability"].contains(ledgerHomeField($0,"accountType")) && ledgerHomeField($0,"id") != book+"_receivable" && $0["archived"] != .bool(true) }
    }
    private var categories: [HomeRow] { model.accounts.filter { ledgerHomeField($0,"accountType") == "expense" && $0["archived"] != .bool(true) } }
    private var remaining: Decimal? { Decimal(string:ledgerHomeField(period.budget,"remainingMinor")) }
    private var total: Decimal? {
        try? included.reduce(Decimal.zero) { sum,line in
            let raw = try AccountLedgerContract.parseAmount(line.amount,currency:currency)
            return sum + (try AccountLedgerContract.minor(raw))
        }
    }
    private func money(_ n: Decimal) -> String {
        let number = ledgerMoney(NSDecimalNumber(decimal:n).stringValue,currency)
        return (currency == "CNY" ? "¥" : currency+" ") + number
    }
    private func sourceLabel(_ row:HomeRow) -> String {
        let kinds = period.sourceKinds[ledgerHomeField(row,"id")] ?? []
        var names:[String] = []
        if !ledgerHomeField(row,"importBatchId").isEmpty { names.append("CSV 导入") }
        else if kinds.contains("csv_binding") { names.append("CSV 关联") }
        if kinds.contains("external_identity") { names.append("外部账单") }
        return names.isEmpty ? "账本流水" : names.joined(separator:" · ")
    }
    private func duplicates(for line: HomeLine) -> [HomeRow] {
        guard let amount = try? AccountLedgerContract.parseAmount(line.amount,currency: currency) else { return [] }
        return matches.filter { row in ledgerHomeEntries(row).contains { ledgerHomeField($0,"amountMinor") == amount } }
    }
    private var included: [HomeLine] {
        let existing = matches.flatMap { ledgerHomeEntries($0) }.map { ledgerHomeField($0,"amountMinor") }
        return session.lines.filter { line in
            guard let value = try? AccountLedgerContract.parseAmount(line.amount,currency:currency) else { return true }
            return checked.contains(line.id) || !existing.contains(value)
        }
    }
    private var matches: [HomeRow] {
        guard !session.lines.isEmpty else { return [] }
        let amounts = Set(session.lines.compactMap { try? AccountLedgerContract.parseAmount($0.amount,currency:currency) })
        return period.transactions.filter { row in
            row["voided"] != .bool(true) && ledgerHomeField(row,"businessDate") == session.date && ledgerHomeField(row,"kind") == "expense" &&
            ledgerHomeEntries(row).contains { amounts.contains(ledgerHomeField($0,"amountMinor")) }
        }
    }

    private func persist() {
        guard valid,!session.restoreFailed,!session.busy else { return }
        do { try model.runtime.service.store.saveHome(session.snapshot,book:book,stamp:owner) }
        catch { session.message = "草稿未能保存，请核对流水。" }
    }
    private func stopVoice() {
        activeVoice?.stopLedgerVoice()
        activeVoice = nil
    }
    private func scan(_ data:Data) {
        guard valid,!session.masked else { return }
        reading = true
        let before = session.input
        Task {
            defer { reading = false }
            do {
                let result = try await Task.detached { try LedgerImageReader.recognize(data) }.value
                guard valid,!session.masked,session.input == before else { return }
                session.input = result
                session.message = "图片文字已填入，请先核对日期、项目和金额。"
            } catch { if valid { session.message = "未能识别图片，请重新选图或手填。" } }
        }
    }
    var body: some View {
        homeContent
            .onChange(of:session.snapshot) { _,_ in persist() }
            .onChange(of:phase) { _,next in if next != .active { stopVoice();persist() } }
            .onDisappear { stopVoice();persist() }
            #if os(iOS)
            .photosPicker(isPresented:$selecting,selection:$photo,matching:.images)
            .onChange(of:photo) { _,item in
                guard let item else { return }
                Task {
                    defer { photo = nil }
                    if let data = try? await item.loadTransferable(type:Data.self) { scan(data) }
                    else { session.message = "未能打开图片，请重新选择。" }
                }
            }
            .fullScreenCover(isPresented:$camera) {
                LedgerCamera { data in camera = false; if let data { scan(data) } }
            }
            #else
            .fileImporter(isPresented:$selecting,allowedContentTypes:[.image]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    scan(try Data(contentsOf:url,options:.mappedIfSafe))
                } catch { session.message = "未能打开图片，请重新选择。" }
            }
            .dropDestination(for:URL.self) { urls,_ in
                guard !session.masked,let url = urls.first,url.isFileURL else { return false }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf:url,options:.mappedIfSafe) else { return false }
                if UTType(filenameExtension:url.pathExtension)?.conforms(to:.image) == true { scan(data); return true }
                guard ["csv","txt","tsv"].contains(url.pathExtension.lowercased()),data.count < 100000,let text = String(data:data,encoding:.utf8) else { return false }
                session.input = text; session.message = "已读取文本，批量导入请使用＋里的导入账单。"
                return true
            }
            #endif
    }
    private var homeContent:some View {
        VStack(spacing: 0) {
            toolbar
            if session.restoreFailed {
                Text("草稿未能恢复，已暂停写入。请重试或切换账本。")
                Button("重新读取草稿") {
                    guard valid else { return }
                    do {
                        let restored = try model.runtime.service.store.readHome(book,stamp:owner)
                        session.restore(restored)
                        session.restoreFailed = false
                    } catch { session.restoreFailed = true }
                }.frame(minHeight:44)
            } else if session.masked {
                Text("••••").font(.largeTitle).frame(maxHeight:.infinity)
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
                        if loadFailed {
                            Button("重新读取账本") { model.reload() }.frame(minHeight:44)
                        }
                        if advanced && !book.isEmpty {
                            AccountLedgerDialoguePanel(model:model,book:book,owner:owner,initial:dialogueInput)
                        } else {
                            if ready || book.isEmpty { headline }
                            if session.reviewing { preview }
                            else {
                                if !session.receipt.isEmpty {
                                    Button("已记 \(session.receipt.count) 笔 · 撤销") { submit(undo:true) }.disabled(session.busy)
                                }
                                if !session.lines.isEmpty { Button("继续核对草稿") { session.reviewing = true; session.analyzing = false } }
                                if ready && !book.isEmpty { insights }
                                if !session.analyzing && !book.isEmpty { recent }
                            }
                        }
                    }.frame(maxWidth:720,alignment:.leading).padding(.vertical,20)
                }
                .id(responseID)
                if !session.message.isEmpty {
                    Text(session.message).font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity,alignment:.leading)
                        .fixedSize(horizontal:false,vertical:true).padding(.vertical,6)
                }
                if !advanced { composer }
            }
        }
        .padding(.horizontal,16).padding(.bottom,10)
        .onAppear {
            if session.privateInputPending && valid && !session.masked {
                session.privateInputPending = false
                send()
            }
        }
        .onChange(of:session.privateInputPending) { _,pending in
            guard pending,valid,!session.masked,!session.busy else { return }
            session.privateInputPending = false
            send()
        }
        .onChange(of:session.masked) { _,hidden in if hidden { detail = nil; advanced = false; dialogueInput = ""; stopVoice() } }
        .onChange(of:session.lines) { _,_ in checked.removeAll() }
        .onChange(of:matches) { _,_ in checked.removeAll() }
        .onChange(of:period.sourceKinds) { _,_ in checked.removeAll() }
        .task(id:"\(model.dataRevision)|\(session.offset)") {
            guard !book.isEmpty,valid else { return }
            ready = false
            loadFailed = false
            period = LedgerPeriod()
            let service = model.runtime.service
            let id = book, stamp = owner, tz = zone, offset = session.offset
            do {
                let result = try await Task.detached { try LedgerPeriod.load(service:service,book:id,zone:tz,offset:offset,owner:stamp) }.value
                guard valid,!Task.isCancelled else { return }
                period = result
                if session.message == "账本读取失败，请重新读取后核对。" { session.message = "" }
                ready = true
            } catch { if valid && !Task.isCancelled { loadFailed = true; session.message = "账本读取失败，请重新读取后核对。" } }
        }
    }

    private var toolbar: some View {
        HStack {
            if !session.masked && (session.reviewing || session.analyzing || advanced) {
                Button("‹ 财务") { session.reviewing = false; session.analyzing = false; session.weekdays = false; advanced = false; dialogueInput = "" }
            } else if let onExit {
                Button("‹ 工作台",action:onExit).frame(minHeight:48)
            }
            Menu {
                ForEach(model.books.indices,id:\.self) { i in
                    let candidate = model.books[i]
                    Button(ledgerHomeField(candidate,"name")) {
                        guard valid, !session.busy else { return }
                        persist()
                        stopVoice()
                        model.selectBook(ledgerHomeField(candidate,"id"))
                        model.open("总览")
                    }.disabled(candidate["archived"] == .bool(true))
                }
                Button("新建账本") { model.form = "book"; model.detailActive = true }
            } label: { Text(book.isEmpty ? "个人账本" : ledgerHomeField(model.selectedBook,"name")).lineLimit(1) }
            Spacer()
            if !session.reviewing && !book.isEmpty {
                Menu(period.start.isEmpty ? "月份" : String(period.start.prefix(7))) {
                    Button("上个月") { session.offset -= 1 }
                    Button("下个月") { session.offset += 1 }.disabled(session.offset == 0)
                    Button("本月") { session.offset = 0 }
                }
            }
            Button { if !session.restoreFailed { session.masked.toggle() } } label: {
                Image(systemName:session.masked ? "eye.slash" : "eye").frame(minWidth:36,minHeight:44)
            }.accessibilityLabel(session.masked ? "显示金额" : "隐藏金额")
            if !book.isEmpty && !session.masked {
                Menu {
                    if !session.questions.isEmpty {
                        Menu("最近提问") {
                            ForEach(session.questions,id:\.self) { q in Button(q) { session.input = q }.disabled(!session.input.isEmpty || !session.lines.isEmpty) }
                            Button("清空最近提问") { session.questions = [] }
                        }
                    }
                    Button("设置预算") { model.open("预算") }
                    Menu("待处理") {
                        if !session.lines.isEmpty { Button("记账草稿") { session.reviewing = true } }
                        Button("导入草稿") { model.open("导入草稿") }
                        Button("待核对") { model.open("待核对") }
                    }
                    Menu("目标与计划") {
                        Button("储蓄目标") { model.open("储蓄目标") }
                        Button("周期计划") { model.open("周期计划") }
                    }
                    Menu("账本设置") {
                        Button("账户") { model.open("账户") }
                        Button("收支分类") { model.open("收支分类") }
                    }
                    #if os(macOS)
                    Button("更多对话与共享") { dialogueInput = ""; advanced.toggle(); responseID = UUID() }
                    #endif
                } label: { Image(systemName:"ellipsis").frame(minWidth:36,minHeight:44) }.accessibilityLabel("更多")
            }
        }.disabled(session.busy).frame(minHeight:48)
    }

    @ViewBuilder private var headline: some View {
        if let remaining,let limit = Decimal(string:ledgerHomeField(period.budget,"effectiveLimitMinor")) ?? Decimal(string:ledgerHomeField(period.budget,"limitMinor")),limit > 0 {
            Text(remaining < 0 ? "已超预算" : "本月预算剩余").foregroundStyle(.secondary)
            Button { model.open("预算") } label: {
                Text(money(abs(remaining))).font(session.reviewing ? .title3 : .largeTitle).bold().foregroundStyle(.primary)
            }.buttonStyle(.plain)
            if !session.reviewing {
                Text("已支出 "+money(limit-remaining)+"  /  预算 "+money(limit)).foregroundStyle(.secondary)
                ProgressView(value:min(1,max(0,NSDecimalNumber(decimal:(limit-remaining)/limit).doubleValue)))
            }
        } else if model.transactions.isEmpty {
            if !session.reviewing {
                Text("今天花了什么？").font(.title.bold())
                Button("午饭 32 元") { session.input = "午饭 32 元" }.frame(minHeight:48)
            }
        } else if let net = Decimal(string:ledgerHomeField(period.summary,"expenseMinor")) {
            Text("已记净支出").foregroundStyle(.secondary)
            Text(money(net)).font(session.reviewing ? .title3 : .largeTitle).bold()
            if let income = Decimal(string:ledgerHomeField(period.summary,"incomeMinor")) { Text("收入 "+money(income)).foregroundStyle(.secondary) }
        }
    }

    private var recent: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("最近记录").font(.headline)
                Spacer()
                Button("全部记录 ›") { model.open("流水") }
            }
            ForEach(period.recent) { row in movement(row) }
        }
    }
    private func movement(_ row: HomeMovement) -> some View {
        Button { detail = row.id } label: {
            HStack {
                Image(systemName:row.label == "打车" ? "car" : "receipt").foregroundStyle(Color.accentColor)
                VStack(alignment:.leading) {
                    Text(row.label)
                    Text(row.day).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(money(row.amount)).monospacedDigit()
            }.frame(minHeight:48).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .popover(isPresented:Binding(get:{ detail == row.id },set:{ if !$0 { detail = nil } })) {
            VStack(alignment:.leading,spacing:14) {
                Text(row.label).font(.headline)
                Text(row.day+" · "+money(row.amount))
                Button("查看原始流水") { detail = nil; model.open("流水"); model.showTransaction(row.id) }
                Button("关闭") { detail = nil }
            }.padding(24)
            #if os(iOS)
            .presentationDetents([.medium])
            #endif
        }
    }
    private func sum(_ rows:[HomeMovement]) -> Decimal { rows.reduce(Decimal.zero) { $0+$1.amount } }
    private func changesByCategory(_ current:[HomeMovement],_ prior:[HomeMovement]) -> [(String,Decimal)] {
        var totals:[String:Decimal] = [:]
        for row in current { totals[row.label,default:0] += row.amount }
        for row in prior { totals[row.label,default:0] -= row.amount }
        return totals.map { ($0.key,$0.value) }
    }
    @ViewBuilder private var insights: some View {
        let rows = period.expenses.filter { !session.weekdays || $0.weekday }
        let current = rows.filter { $0.day >= period.start }
        let prior = rows.filter { $0.day <= period.previousEnd }
        let delta = sum(current)-sum(prior)
        let changes = changesByCategory(current,prior)
        let leader = changes.max { $0.1 < $1.1 }
        if session.analyzing {
            Text("所选时段支出 "+money(sum(current))+" · "+String(current.count)+" 笔").font(.headline)
            Button(session.weekdays ? "仅工作日 ×" : "只看工作日呢？") { session.weekdays.toggle() }
            if let leader, !prior.isEmpty, !current.isEmpty, leader.1 > 0 {
                Text(leader.0+"多花了 "+money(leader.1)).font(.title2.bold())
                if delta > 0 { Text("占总增量的 "+String(format:"%.0f",NSDecimalNumber(decimal:leader.1/delta).doubleValue*100)+"%") }
                let a = current.filter { $0.label == leader.0 }
                let b = prior.filter { $0.label == leader.0 }
                let scale = max(1,max(sum(a),sum(b)))
                bar(period.start+" 至 "+period.end,sum(a),scale,false)
                bar(period.previousStart+" 至 "+period.previousEnd,sum(b),scale,true)
                Button(amountOrder ? "按日期排序" : "按金额排序") { amountOrder.toggle() }
                let selected = previous ? b : a
                ForEach(amountOrder ? selected.sorted { $0.amount > $1.amount } : selected) { row in movement(row) }
            } else {
                Text("同期数据不足或没有增加的分类。")
                Text(period.start+" 至 "+period.end+" · "+String(current.count)+" 笔")
                Text(period.previousStart+" 至 "+period.previousEnd+" · "+String(prior.count)+" 笔")
            }
        } else if !matches.isEmpty {
            Button("有可能重复的流水，核对一下 ›") { session.reviewing = true }
        } else if !model.conflicts.isEmpty || (period.summary["pendingTransactionCount"] ?? .number(0)) != .number(0) {
            Button("有记录待核对 ›") { model.open("待核对") }
        } else if delta > 0, !prior.isEmpty, let leader {
            Button("比上月同期多花 "+money(delta)+"，主要是"+leader.0+"。  看原因 ›") { session.analyzing = true }
        }
    }
    private func bar(_ range:String,_ amount:Decimal,_ scale:Decimal,_ old:Bool) -> some View {
        Button { previous = old } label: {
            VStack(alignment:.leading) {
                Text(range+" · "+money(amount))
                ProgressView(value:max(0,NSDecimalNumber(decimal:amount/scale).doubleValue)).tint(old ? Color.secondary : Color.accentColor)
            }.frame(minHeight:48)
        }.accessibilityLabel(range+"，"+money(amount))
    }


    private var preview: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(book.isEmpty ? "待确认 · 首笔将创建个人账本 · 现金 · 其他支出" : "待确认 · "+session.date).font(.headline)
            ForEach($session.lines) { $line in
                HStack {
                    TextField("项目",text:$line.label)
                    TextField(currency,text:$line.amount)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .multilineTextAlignment(.trailing)
                }.textFieldStyle(.roundedBorder).frame(minHeight:44)
                if !book.isEmpty {
                    HStack {
                        Picker("分类",selection:$line.category) {
                            ForEach(categories.indices,id:\.self) { i in Text(ledgerHomeField(categories[i],"name")).tag(ledgerHomeField(categories[i],"id")) }
                        }
                        Picker("账户",selection:$line.account) {
                            Text("选择账户").tag("")
                            ForEach(funding.indices,id:\.self) { i in Text(ledgerHomeField(funding[i],"name")).tag(ledgerHomeField(funding[i],"id")) }
                        }
                    }.pickerStyle(.menu).frame(minHeight:44)
                }
                let candidates = duplicates(for:line)
                if !candidates.isEmpty {
                    Text("可能重复 · "+session.date+" · "+line.amount+" · 共 \(candidates.count) 笔")
                    ForEach(candidates.indices,id:\.self) { index in
                        let row = candidates[index]
                        Text("已记 "+ledgerHomeField(row,"note")+" / 草稿 "+line.label+" · "+sourceLabel(row))
                    }
                    Toggle("默认跳过，勾选后另记这笔",isOn:Binding(get:{checked.contains(line.id)},set:{ keep in
                        if keep { checked.insert(line.id) } else { checked.remove(line.id) }
                    })).frame(minHeight:48)
                }
                if session.lines.count > 1 { Button("移除这笔") { session.lines.removeAll { $0.id == line.id } } }
                Divider()
            }
            if !book.isEmpty {
                Button("＋ 新增分类") { persist(); model.open("收支分类");model.selectedAccountID = nil;model.selectedTransactionID = nil;model.form = "category";model.detailActive = true }
            }
            if included.count < session.lines.count { Text("已跳过 "+String(session.lines.count-included.count)+" 笔") }
            if let total {
                Text("合计 "+money(total)).bold()
                if let remaining { Text("预计剩余 "+money(remaining-total)) }
            } else { Text("请核对金额").foregroundStyle(.secondary) }
            Button { submit(undo:false) } label: {
                Text("确认记账").foregroundStyle(onAccent).frame(maxWidth:.infinity,minHeight:44)
            }.buttonStyle(.borderedProminent)
            .disabled((!book.isEmpty && !ready) || total == nil || !session.input.isEmpty || included.isEmpty || included.contains { $0.label.isEmpty || (!book.isEmpty && $0.account.isEmpty) })
            Button("取消") { session.clearDraft() }.frame(minHeight:44)
        }.padding(16).background(surface,in:RoundedRectangle(cornerRadius:16)).disabled(session.busy)
    }

    private var composer: some View {
        HStack {
            Menu {
                #if os(iOS)
                Button("拍照识别") {
                    guard UIImagePickerController.isSourceTypeAvailable(.camera) else { session.message = "相机不可用，请选图或手填。";return }
                    Task {
                        if await AVCaptureDevice.requestAccess(for:.video),valid,!session.masked { camera = true }
                        else { session.message = "未开启相机，仍可选图或手填。" }
                    }
                }
                #endif
                Button("选择账单图片") { selecting = true }
                Button("手动记支出") { if session.lines.isEmpty { begin([newLine("","")]) }; session.reviewing = true }
                if !book.isEmpty {
                    Button("更多收支类型") { model.form = "record"; model.detailActive = true }
                    Button("导入账单") { model.open("导入草稿") }
                }
            } label: { Image(systemName:"plus").frame(minWidth:36,minHeight:44) }.accessibilityLabel("添加")
            #if os(macOS)
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            #endif
            TextField(session.reviewing ? "继续说，或直接修改" : "说一笔开销，或问问钱花在哪了",text:$session.input)
                .textFieldStyle(.plain).frame(maxWidth:.infinity,minHeight:44)
                .layoutPriority(1).submitLabel(.send).onSubmit { send() }
                .submitScope()
                .accessibilityIdentifier("finance.message")
            if reading { ProgressView() }
            if activeVoice != nil || (source != nil && session.input.isEmpty) {
                Button {
                    if activeVoice != nil { stopVoice() }
                    else if let source {
                        activeVoice = source
                        source.beginLedgerVoice({ text in
                            guard valid,activeVoice != nil,!session.masked else { return }
                            session.input = text
                        }, failure:{ message in stopVoice();session.message = message })
                    }
                } label: { Image(systemName:activeVoice == nil ? "mic" : "stop.fill").frame(width:44,height:44) }
                .accessibilityLabel(activeVoice == nil ? "语音输入" : "结束录音")
            } else {
            Button(action:send) {
                Image(systemName:"arrow.up").foregroundStyle(Color.black).frame(width:32,height:32).background(yellow,in:Circle()).frame(width:48,height:48).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("发送").accessibilityIdentifier("finance.send")
                .disabled(session.input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(8).background(surface,in:RoundedRectangle(cornerRadius:16)).disabled(session.busy)
    }

    private func newLine(_ label:String,_ amount:String) -> HomeLine {
        let group = ["打车":"交通","地铁":"交通","午饭":"餐饮","晚饭":"餐饮","早餐":"餐饮","咖啡":"餐饮"][label]
        let category = categories.first { ledgerHomeField($0,"name") == label } ?? categories.first { ledgerHomeField($0,"name") == group }
        return HomeLine(label:label,amount:amount,account:funding.count == 1 ? ledgerHomeField(funding.first,"id") : "",category:category.map { ledgerHomeField($0,"id") } ?? book+"_expense")
    }
    private func begin(_ lines:[HomeLine]) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.timeZone = TimeZone(identifier:zone)
        formatter.dateFormat = "yyyy-MM-dd"
        session.date = formatter.string(from:Date())
        session.offset = 0
        session.lines = lines
        session.reviewing = true
        session.analyzing = false
        session.input = ""
        session.message = ""
    }
    private func send() {
        guard valid,model.dataScope == owner,!session.masked,!session.busy else { return }
        var raw = session.input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        stopVoice()
        defer { if session.input.isEmpty { responseID = UUID() } }
        raw = ledgerHomeMessage(raw)
        session.message = ""
        if let request = raw.wholeMatch(of: /每月\s*([1-9]|[12][0-9]|3[01])\s*[号日]\s*提醒我\s*(.{1,40})/) {
            guard !book.isEmpty else { session.message = "请先创建账本，再设置周期计划。";return }
            session.input = ""
            model.open("周期计划")
            model.scheduleSuggestion = (String(request.2), String(request.1))
            model.selectedScheduleID = nil
            model.form = "schedule-new"
            model.detailActive = true
            return
        }
        if raw.range(of:"工作日|上月|原因|花了多少|花在哪|查账|支出多少",options:.regularExpression) != nil {
            guard !book.isEmpty else { session.message = "还没有流水。先说一笔开销，例如「午饭 32」。"; return }
            guard ready else { session.message = "账本尚未读完，请稍后重新发送。"; return }
        }
        if raw.range(of:"工作日|上月|原因|还能花|花了多少|花在哪|查账|支出多少",options:.regularExpression) != nil {
            session.questions = Array(([raw]+session.questions.filter { $0 != raw }).prefix(6))
        }
        if raw.range(of:"工作日|上月|原因|花了多少|花在哪|查账|支出多少",options:.regularExpression) != nil {
            session.weekdays = raw.contains("工作日")
            session.analyzing = true
            session.reviewing = false
            session.input = ""
            return
        }
        if raw.contains("还能花") {
            session.message = remaining.map { "预算剩余 "+money($0) } ?? "这个月的预算上限是多少？请从更多设置预算。"
            session.input = ""
            return
        }
        if raw.range(of:"准备|打算|试算",options:.regularExpression) != nil {
            let amounts = raw.matches(of: /[0-9]+(?:\.[0-9]+)?/)
            guard amounts.count == 1,let n = try? AccountLedgerContract.parseAmount(String(amounts[0].output),currency:currency),let amount = Decimal(string:n) else { session.message = "想试算多少钱？"; return }
            session.message = "仅试算，未入账 · "+(remaining.map { "预计剩余 "+money($0-amount) } ?? "预计支出 "+money(amount))
            session.input = ""
            return
        }
        if !session.lines.isEmpty {
            guard let edit = ledgerHomeCorrection(raw,labels:session.lines.map(\.label)) else {
                session.message = "请说「打车改成 30」，或直接修改金额。"; return
            }
            session.lines[edit.index].amount = edit.amount
            session.input = ""
            session.reviewing = true
            return
        }
        if !book.isEmpty, raw.range(of:"^(工资|奖金|收入|其他收入|转账|还款|退款|更正|分摊收回)|预算[ ]*[0-9]",options:.regularExpression) != nil {
            guard ready else { session.message = "账本尚未读完，请稍后重新发送。"; return }
            dialogueInput = raw
            session.input = ""
            advanced = true
            return
        }
        let wechat = raw.hasSuffix("，都是微信付的")
        if wechat { raw.removeLast("，都是微信付的".count) }
        guard raw.range(of:"工资|奖金|昨晚|收入|退款|转账|报销|还款|昨天|明天|预算|改成|别记|不记|每|提醒|两杯|收到",options:.regularExpression) == nil else { session.message = "请核对类型、日期和合计金额，或从＋手填。"; return }
        var lines:[HomeLine] = []
        guard let items = ledgerHomeItems(raw) else {
            session.message = "未入账。请说「晚饭 68，打车 35」，或问「本月花了多少」。"; return
        }
        for item in items {
            var line = newLine(item.label,item.amount)
            if wechat && !book.isEmpty { line.account = ledgerHomeField(funding.first { ledgerHomeField($0,"name") == "微信" },"id") }
            lines.append(line)
        }
        begin(lines)
    }

    private func submit(undo:Bool) {
        guard valid,!session.busy,undo || ready || book.isEmpty else { return }
        let lines = included, prior = session.receipt, service = model.runtime.service
        let stamp = owner, current = book, date = session.date, request = session.request, tz = zone
        let approvedAmounts = Set(lines.compactMap { try? AccountLedgerContract.parseAmount($0.amount,currency:currency) })
        let known = matches.filter { row in ledgerHomeEntries(row).contains { approvedAmounts.contains(ledgerHomeField($0,"amountMinor")) } }
        let allowed = !checked.isEmpty, unit = currency
        session.busy = true
        Task {
            defer { session.busy = false }
            do {
                let result = try await Task.detached { () throws -> (String,[HomeRow]) in
                    try LedgerHomeWrite.apply(service:service, stamp:stamp, current:current, date:date,
                        request:request, tz:tz, unit:unit, lines:lines, prior:prior, known:known, allowed:allowed, undo:undo)
                }.value
                if !undo { session.clearDraft() }
                guard model.runtime.contextStamp == stamp else { return }
                let target = model.homeSession(result.0)
                if current.isEmpty { target.questions = session.questions; session.questions = [] }
                target.receipt = result.1
                target.message = undo ? "已撤销" : ""
                if current.isEmpty && model.selectedBookID == nil { model.selectBook(result.0); model.open("总览") }
                model.reload()
            } catch { if valid { session.message = error.localizedDescription; model.reload() } }
        }
    }
}
