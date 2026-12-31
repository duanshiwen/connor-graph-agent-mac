import Foundation

private typealias Row = [String: ConnorJSONValue]
private func field(_ row: Row, _ key: String) -> String { AccountLedgerContract.text(row,key) }
private func captures(_ pattern: String, _ input: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: #"\A"# + pattern + #"\z"#),
          let hit = regex.firstMatch(in: input,range: NSRange(input.startIndex...,in: input)) else { return nil }
    return (1..<hit.numberOfRanges).map { i in
        Range(hit.range(at: i),in: input).map { String(input[$0]) } ?? ""
    }
}

struct LedgerSpending: Equatable, Sendable {
    let label: String
    let amount: String

    static func parse(_ input: String, previous: [Self]) throws -> [Self] {
        if let edit = captures(#"([一-龥]+?)\s*(改为|改成|先别记|不记了)\s*([0-9]+(?:\.[0-9]{1,2})?)?元?"#,input) {
            let indices = previous.indices.filter { previous[$0].label == edit[0] }
            guard indices.count == 1,let i = indices.first,edit[1].hasPrefix("改") == !edit[2].isEmpty
            else { throw AccountLedgerError.invalid("请把要保留的几笔重新说一遍。") }
            var result = previous
            if edit[2].isEmpty { result.remove(at: i) }
            else { result[i] = Self(label: edit[0],amount: edit[2]) }
            return result
        }
        let parts = input.components(separatedBy: CharacterSet(charactersIn: "，、,"))
        guard parts.count <= 12,input.range(of: "打算|准备|试算|够不够|预算|提醒|退款|报销|转账|还款|昨天|昨晚|明天|每|两杯|收入|收到|别记|不记|计划|改为|改成",options: .regularExpression) == nil
        else { throw AccountLedgerError.invalid("这笔已经付了吗？请只说今天已付的项目和合计金额。") }
        return try parts.map {
            guard let item = captures(#"\s*(?:帮我记|记一笔)?([一-龥]{1,20})\s*([0-9]+(?:\.[0-9]{1,2})?)元?\s*"#,$0)
            else { throw AccountLedgerError.invalid("请按「午饭 28，地铁 4」告诉我今天的支出。") }
            return Self(label: item[0],amount: item[1])
        }
    }
}

actor AccountLedgerDialogue {
    struct Reply: Sendable {
        let text: String
        var token: String? = nil
        var ids: [String] = []
    }
    private struct Line {
        let item: LedgerSpending
        let category: Row
        let minor: String
    }
    private struct Draft {
        let token = UUID().uuidString
        let created = ContinuousClock.now
        let root: Row
        let account: Row?
        let date: String
        let lines: [Line]
        let similar: Set<String>
        var valid: Bool { created.duration(to: .now) < .seconds(900) }
    }
    private var current: Draft?
    private var receipt: (String,Reply)?
    private let service: AccountLedgerService
    private let book: String
    private let owner: String

    init(service: AccountLedgerService,book: String,owner: String) {
        self.service = service
        self.book = book
        self.owner = owner
    }
    private func similar(_ date: String,_ lines: [Line]) throws -> Set<String> {
        let rows = try service.store.list(collection: "finance_transactions",bookID: book)
        return Set(rows.compactMap { row -> String? in
            guard field(row,"businessDate") == date,field(row,"kind") == "expense",row["voided"] != .bool(true),
                  case .array(let entries)? = row["entries"] else { return nil }
            for case .object(let e) in entries where lines.contains(where: { $0.minor == field(e,"amountMinor") }) {
                return field(row,"id")
            }
            return nil
        })
    }
    private func month(_ date: String) -> (String,String) {
        let year = Int(date.prefix(4)) ?? 0
        let number = Int(date.dropFirst(5).prefix(2)) ?? 0
        return (String(date.prefix(7))+"-01",String(format: "%04d-%02d-01",year + (number == 12 ? 1 : 0),number % 12 + 1))
    }
    private func monthlyPlans(_ first: String,_ end: String,_ category: String) throws -> [Row] {
        try service.store.list(collection: "finance_plans",bookID: book).filter {
            AccountLedgerBudget.isBudget(collection: "finance_plans",value: $0) && $0["archived"] != .bool(true)
                && field($0,"fromDate") == first && field($0,"toExclusive") == end && field($0,"categoryId") == category
        }
    }
    private func remaining(_ first: String,_ end: String,_ name: String,_ currency: String) throws -> Reply {
        var category = ""
        if !name.isEmpty && name != "总预算" {
            let label = Self.names[name] ?? name
            let accounts = try service.store.list(collection: "finance_accounts",bookID: book).filter {
                field($0,"accountType") == "expense" && field($0,"name") == label && $0["archived"] != .bool(true)
            }
            guard accounts.count == 1,let row = accounts.first else { return Reply(text: "请用账本里的分类名称告诉我想查哪一项。") }
            category = field(row,"id")
        }
        let plans = try monthlyPlans(first,end,category)
        let target = category.isEmpty ? "总预算" : name
        guard let plan = plans.first else { return Reply(text: "本月未设"+target+"，各分类额度不能相加。") }
        guard plans.count == 1 else { return Reply(text: "本月有多个匹配预算，请在预算列表选择范围。") }
        let view = try service.budgetPreview(bookID: book,id: field(plan,"id"),limit: 1)
        let value = field(view,"remainingMinor")
        guard !value.isEmpty else { return Reply(text: "预算暂时无法计算，请先核对账本。") }
        var text = first+" 起本月 "+field(plan,"name")+" · 有效额度 "+ledgerMoney(field(view,"limitMinor"),currency)
        text += " · 已记净支出 "+ledgerMoney(field(view,"usedMinor"),currency)
        text += value.hasPrefix("-") ? " · 超出 "+ledgerMoney(String(value.dropFirst()),currency) : " · 剩余 "+ledgerMoney(value,currency)
        text += " "+currency+"。"
        text += view["recordedAmountsComplete"] == .bool(true) ? "仅按已记流水。" : "部分记录待核对。"
        return Reply(text: text)
    }
    private static let names = ["早餐":"餐饮","午饭":"餐饮","午餐":"餐饮","晚饭":"餐饮","晚餐":"餐饮","吃饭":"餐饮","中午面":"餐饮","地铁":"交通","打车":"交通","公交":"交通"]
    func respond(_ input: String,account: String,token: String?) throws -> Reply {
        try service.store.inContext(expected: owner) {
            let raw = input.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。")))
            if ["确认","好","可以","对","确实两笔"].contains(raw) { return try confirm(token,duplicate: raw == "确实两笔") }
            let old = current
            current = nil
            receipt = nil
            if ["取消","先别记"].contains(raw) { return Reply(text: "已取消，没有写入。") }
            guard let root = try service.store.get(collection: "finance_books",id: book),
                  let zone = TimeZone(identifier: field(root,"timeZone")) else { throw AccountLedgerError.invalid("请重新选择账本。") }
            let currency = field(root,"currency")
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = "yyyy-MM-dd"
            let date = formatter.string(from: Date())
            let (first,end) = month(date)
            if let query = captures(#"(?:这月|这个月|本月)?([一-龥]*?)(?:还能花多少|还剩多少)[？?]?"#,raw) {
                return try remaining(first,end,query[0],currency)
            }
            if ["这个月花了多少","本月支出","查账"].contains(raw) {
                let summary = try service.summary(bookID: book,from: first,toExclusive: end)
                return Reply(text: first+" 起本月已记净支出 "+ledgerMoney(field(summary,"expenseMinor"),currency)+" "+currency+"，仅含已纳入流水。")
            }
            let budget = captures(#"(?:这个月|本月)?([一-龥]{1,12}?)(?:预算|控制在)\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,raw)
            let previous = old.flatMap { $0.valid && $0.date == date && $0.account != nil ? $0.lines.map(\.item) : nil } ?? []
            let items = try budget.map { [LedgerSpending(label: $0[0],amount: $0[1])] } ?? LedgerSpending.parse(raw,previous: previous)
            if items.isEmpty { return Reply(text: "已取消，没有入账。") }
            let accounts = try service.store.list(collection: "finance_accounts",bookID: book).filter { $0["archived"] != .bool(true) }
            let funding = budget == nil ? accounts.first { field($0,"id") == account && account != book+"_receivable" && ["asset","liability"].contains(field($0,"accountType")) } : nil
            guard funding != nil || budget != nil else { throw AccountLedgerError.invalid("从哪里付的？请选择付款账户后再发一次。") }
            let names = Self.names
            let categories = accounts.filter { field($0,"accountType") == "expense" }
            let lines = try items.map { item -> Line in
                let name = names[item.label] ?? item.label
                let exact = categories.filter { field($0,"name") == item.label }
                var matches = exact.isEmpty ? categories.filter { field($0,"name") == name } : exact
                if matches.isEmpty,budget == nil,names[item.label] != nil || item.label == "咖啡" {
                    matches = categories.filter { field($0,"id") == book+"_expense" }
                }
                guard matches.count == 1,let category = matches.first else { throw AccountLedgerError.invalid("无法唯一匹配「\(name)」，请用现有支出分类名称。") }
                return Line(item: item,category: category,minor: try AccountLedgerContract.parseAmount(item.amount,currency: currency))
            }
            let matches: Set<String> = budget == nil ? try similar(date,lines) : []
            if budget != nil,let line = lines.first,try !monthlyPlans(first,end,field(line.category,"id")).isEmpty {
                throw AccountLedgerError.invalid("这个分类已有当月预算，请在预算详情核对后修改。")
            }
            let draft = Draft(root: root,account: funding,date: date,lines: lines,similar: matches)
            var text = field(root,"name")+" · "
            text += funding.map { date+" · 支出 · "+field($0,"name") } ?? (first+" 至 "+end+"（不含）· 新建预算")
            var total = Decimal.zero
            for line in lines {
                total += try AccountLedgerContract.minor(line.minor)
                text += "\n"+line.item.label+" · "+field(line.category,"name")+" "+line.item.amount+" "+currency
            }
            if lines.count > 1 { text += "\n共 \(lines.count) 笔 "+ledgerMoney(NSDecimalNumber(decimal: total).stringValue,currency)+" "+currency }
            if !matches.isEmpty { text += "\n当天已有同金额支出，请核对流水。确需另记请回复「确实两笔」。" }
            current = draft
            return Reply(text: text,token: draft.token)
        }
    }

    private func confirm(_ token: String?,duplicate: Bool) throws -> Reply {
        if let receipt,receipt.0 == token { return receipt.1 }
        guard let d = current,d.token == token,d.valid else { throw AccountLedgerError.invalid("草案已变更或过期，请重新预览。") }
        guard d.similar.isEmpty || duplicate else { throw AccountLedgerError.invalid("请先核对同金额支出。") }
        var ids: [String] = []
        try service.store.transaction {
            guard try service.store.get(collection: "finance_books",id: book) == d.root else { throw AccountLedgerError.invalid("账本已变化。") }
            for row in d.lines.map(\.category) + [d.account].compactMap({ $0 }) {
                guard try service.store.get(collection: "finance_accounts",id: field(row,"id")) == row else { throw AccountLedgerError.invalid("账户或分类有变化，请重新预览。") }
            }
            if d.account != nil,try similar(d.date,d.lines) != d.similar { throw AccountLedgerError.invalid("流水有变化，请重新预览。") }
            for (i,line) in d.lines.enumerated() {
                let request = d.token+"_"+String(i)
                let category = field(line.category,"id")
                if let funding = d.account {
                    let tx = try service.record(bookID: book,kind: "expense",amount: line.item.amount,from: field(funding,"id"),to: category,date: d.date,note: line.item.label,requestID: request)
                    ids.append(field(tx,"id"))
                } else {
                    let (first,end) = month(d.date)
                    guard try monthlyPlans(first,end,category).isEmpty else { throw AccountLedgerError.invalid("当月预算已变化，请重新核对。") }
                    _ = try service.createBudget(bookID: book,name: field(line.category,"name"),currency: field(d.root,"currency"),categoryID: category,from: first,toExclusive: end,limitMinor: line.minor,requestID: request)
                }
            }
        }
        current = nil
        let reply = Reply(text: ids.isEmpty ? "本月预算已保存在本机，待同步。" : "已记在本机，待同步。共 \(ids.count) 笔。",ids: ids)
        receipt = (d.token,reply)
        return reply
    }
}
