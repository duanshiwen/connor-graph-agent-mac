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
    var funding = ""

    static func parse(_ input: String, previous: [Self]) throws -> [Self] {
        var input = input.replacingOccurrences(of: "公司报销，先别记",with: "先别记")
        if let match = captures(#"(.*)([一二三四五六七八九])块([零一二三四五六七八九])(?:毛)?"#,input) {
            let digits = Array("零一二三四五六七八九")
            if let a = match[1].first,let b = match[2].first,let i = digits.firstIndex(of: a),let j = digits.firstIndex(of: b) {
                input = match[0]+String(i)+"."+String(j)
            }
        }
        if let change = captures(#"第([一二三四五六七八九])笔换成(.+)"#,input),let n = change[0].first,
           let i = Array("一二三四五六七八九").firstIndex(of: n),previous.indices.contains(i) {
            var result = previous
            result[i].funding = change[1]
            return result
        }
        if let values = captures(#".*(?:两|[二三四五六七八九]|[2-9])[杯份件]\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,input) {
            throw AccountLedgerError.invalid("合计 "+values[0]+"，还是每件 "+values[0]+"？请告诉我分类和合计金额。")
        }
        if let edit = captures(#"([一-龥]+?)\s*(改为|改成|先别记|不记了)\s*([0-9]+(?:\.[0-9]{1,2})?)?元?"#,input) {
            let indices = previous.indices.filter { previous[$0].label == edit[0] }
            guard indices.count == 1,let i = indices.first,edit[1].hasPrefix("改") == !edit[2].isEmpty
            else { throw AccountLedgerError.invalid("请把要保留的几笔重新说一遍。") }
            var result = previous
            if edit[2].isEmpty { result.remove(at: i) }
            else { result[i] = Self(label: edit[0],amount: edit[2],funding: previous[i].funding) }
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
        var alertBudget = ""
        var transferable = false
    }
    private struct Line {
        let item: LedgerSpending
        let category: Row
        let minor: String
        var payment: Row? = nil
    }
    private struct Draft {
        let token = UUID().uuidString.lowercased()
        let created = ContinuousClock.now
        let root: Row
        let account: Row?
        let date: String
        let lines: [Line]
        let similar: Set<String>
        var original: Row? = nil
        var action = ""
        var delta = Decimal.zero
        var impact = ""
        var linked: [Row] = []
        var plan: Row? = nil
        var alert = false
        var remaining = ""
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
    private func similar(_ date: String,_ lines: [Line],_ kind: String = "expense") throws -> Set<String> {
        let rows = try service.store.list(collection: "finance_transactions",bookID: book)
        return Set(rows.compactMap { row -> String? in
            guard field(row,"businessDate") == date,field(row,"kind") == kind,row["voided"] != .bool(true),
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
    private static let names = ["面":"餐饮","早餐":"餐饮","午饭":"餐饮","午餐":"餐饮","晚饭":"餐饮","晚餐":"餐饮","吃饭":"餐饮","中午面":"餐饮","地铁":"交通","打车":"交通","公交":"交通"]
    private func linkedRows(_ id: String) throws -> [Row] {
        try service.store.list(collection: "finance_transactions",bookID: book)
            .filter { field($0,"originalTransactionId") == id && $0["voided"] != .bool(true) }
            .sorted { field($0,"id") < field($1,"id") }
    }

    private func impact(_ date: String,_ category: Row,_ delta: Decimal,_ currency: String) throws -> String {
        let (first,end) = month(date)
        var result = ""
        for scope in ["",field(category,"id")] {
            for plan in try monthlyPlans(first,end,scope) {
                let view = try service.budgetPreview(bookID: book,id: field(plan,"id"),limit: 1)
                let remaining = try AccountLedgerContract.minor(field(view,"remainingMinor"))
                result += "\n"+field(plan,"name")+" · 预算剩余试算 "+ledgerMoney(field(view,"remainingMinor"),currency)
                result += " → "+ledgerMoney(NSDecimalNumber(decimal: remaining-delta).stringValue,currency)
            }
        }
        return result
    }

    private func previewChange(_ parts: [String],_ root: Row,_ account: String,_ date: String,_ last: [String]) throws -> Reply {
        let verb = parts[0],subject = parts[1],amount = parts[2]
        let currency = field(root,"currency")
        let offset = !["更正","撤销"].contains(verb)
        guard (verb == "撤销") == amount.isEmpty else { throw AccountLedgerError.invalid("请明确要更正或实际到账的金额。") }
        let rows = try service.store.list(collection: "finance_transactions",bookID: book)
        let candidates = rows.filter { row in
            guard field(row,"kind") == "expense",row["voided"] != .bool(true) else { return false }
            if subject.hasPrefix("第"),let n = subject.dropFirst().first,let i = Array("一二三四五六七八九").firstIndex(of: n) {
                return last.indices.contains(i) && last[i] == field(row,"id")
            }
            if subject.isEmpty || subject.hasPrefix("刚才") { return last.contains(field(row,"id")) }
            return field(row,"note") == subject && field(row,"businessDate") == date
        }
        guard candidates.count == 1,let row = candidates.first else {
            return Reply(text: candidates.isEmpty ? "请指定今天已记的项目，例如「更正午饭为28」。" : "有多笔匹配，请核对后再操作。",
                         ids: candidates.prefix(8).map { field($0,"id") })
        }
        guard case .array(let entries)? = row["entries"],entries.count == 2 else { throw AccountLedgerError.invalid("请在流水详情核对多项分录。") }
        let lines = entries.compactMap { item -> Row? in if case .object(let value) = item { return value }; return nil }
        let accounts = try service.store.list(collection: "finance_accounts",bookID: book)
        guard let plus = lines.first(where: { !field($0,"amountMinor").hasPrefix("-") }),
              let minus = lines.first(where: { field($0,"amountMinor").hasPrefix("-") }),
              let category = accounts.first(where: { field($0,"id") == field(plus,"accountId") }),
              let funding = accounts.first(where: { field($0,"id") == (offset ? account : field(minus,"accountId")) })
        else { throw AccountLedgerError.invalid("请选择实际到账账户。") }
        let linked = try linkedRows(field(row,"id"))
        guard offset || linked.isEmpty else { throw AccountLedgerError.invalid("请先核对关联退款和分摊收回，原消费未改动。") }
        var before = try AccountLedgerContract.minor(field(plus,"amountMinor"))
        for tx in linked { before -= try AccountLedgerBusinessRules.positive(tx) }
        let minor = verb == "撤销" ? "0" : try AccountLedgerContract.parseAmount(amount,currency: currency)
        let next = try AccountLedgerContract.minor(minor)
        let after = offset ? before-next : next
        guard after >= 0 else { throw AccountLedgerError.invalid("到账金额超过剩余个人承担部分。") }
        let day = offset ? date : field(row,"businessDate")
        let line = Line(item: LedgerSpending(label: field(row,"note"),amount: amount),category: category,minor: minor)
        var draft = Draft(root: root,account: funding,date: day,lines: [line],similar: [])
        draft.original = row
        draft.action = verb
        draft.linked = linked
        draft.delta = after-before
        draft.impact = try impact(day,category,draft.delta,currency)
        current = draft
        var text = [field(root,"name"),day,verb,field(row,"note"),field(category,"name")].joined(separator: " · ")
        text += "\n"+field(funding,"name")+(offset ? " · 实际到账 "+amount+" · 确认已收到才入账" : "")
        text += "\n个人净支出 "+ledgerMoney(NSDecimalNumber(decimal: before).stringValue,currency)
        text += " → "+ledgerMoney(NSDecimalNumber(decimal: after).stringValue,currency)+" "+currency+draft.impact
        return Reply(text: text,token: draft.token)
    }

    private func adjust(_ parts: [String],_ root: Row,_ date: String) throws -> Reply {
        let (first,end) = month(date)
        let currency = field(root,"currency")
        let name = Self.names[parts[1]] ?? parts[1]
        let categories = try service.store.list(collection: "finance_accounts",bookID: book).filter {
            field($0,"name") == name && field($0,"accountType") == "expense" && $0["archived"] != .bool(true)
        }
        guard categories.count == 1,let category = categories.first else { throw AccountLedgerError.invalid("请指定本月已有预算的分类。") }
        let plans = try monthlyPlans(first,end,field(category,"id"))
        guard plans.count == 1,let plan = plans.first else { throw AccountLedgerError.invalid("没有唯一匹配的当月预算，请核对预算列表。") }
        let view = try service.budgetPreview(bookID: book,id: field(plan,"id"),limit: 1)
        let remaining = try AccountLedgerContract.minor(field(view,"remainingMinor"))
        let before = try AccountLedgerContract.minor(field(plan,"limitMinor"))
        let value = try AccountLedgerContract.minor(AccountLedgerContract.parseAmount(parts[3],currency: currency))
        let after = ["增加","多加"].contains(parts[2]) ? before+value : value
        let minor = NSDecimalNumber(decimal: after).stringValue
        _ = try AccountLedgerContract.minor(minor)
        var text = [field(root,"name"),first,name,currency].joined(separator: " · ")
        text += "\n基础额度 "+ledgerMoney(field(plan,"limitMinor"),currency)+" → "+ledgerMoney(minor,currency)
        text += "\n剩余额度 "+ledgerMoney(field(view,"remainingMinor"),currency)+" → "+ledgerMoney(NSDecimalNumber(decimal: remaining+after-before).stringValue,currency)
        if !parts[0].isEmpty { return Reply(text: "仅试算，未保存。\n"+text) }
        let line = Line(item: LedgerSpending(label: name,amount: parts[3]),category: category,minor: minor)
        var draft = Draft(root: root,account: nil,date: date,lines: [line],similar: [])
        draft.plan = plan
        draft.remaining = field(view,"remainingMinor")
        current = draft
        return Reply(text: text,token: draft.token)
    }

    private func movement(_ raw: String,_ root: Row,_ date: String,_ account: String) throws -> Reply? {
        if raw.hasPrefix("信用卡还了") || raw.hasPrefix("信用卡还款") {
            return Reply(text: "从哪个账户还的本金？请说「银行卡还款2000到信用卡」，手续费另记。")
        }
        let move = captures(#"(?:从)?([一-龥A-Za-z0-9]+?)(转|转了|还款|还了)\s*([0-9]+(?:\.[0-9]{1,2})?)元?到([一-龥A-Za-z0-9]+)"#,raw)
        let income = captures(#"(工资|收入|奖金|其他收入)\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,raw)
        guard move != nil || income != nil else { return nil }
        let available = try service.store.list(collection: "finance_accounts",bookID: book).filter {
            $0["archived"] != .bool(true) && field($0,"id") != book+"_receivable"
        }
        let funds = available.filter { ["asset","liability"].contains(field($0,"accountType")) }
        let sources: [Row],targets: [Row],kind: String,label: String,amount: String
        if let income {
            kind = "income"
            label = income[0]
            amount = income[1]
            let categories = available.filter { field($0,"accountType") == "income" }
            let exact = categories.filter { field($0,"name") == label }
            sources = exact.isEmpty ? categories.filter { field($0,"id") == book+"_income" } : exact
            targets = funds.filter { field($0,"id") == account }
        } else if let move {
            kind = move[1].hasPrefix("还") ? "repayment" : "transfer"
            label = kind == "repayment" ? "还款本金" : "本人账户转账"
            amount = move[2]
            sources = funds.filter { field($0,"name") == move[0] }
            targets = funds.filter { field($0,"name") == move[3] }
        } else { return nil }
        guard sources.count == 1,targets.count == 1,let source = sources.first,let target = targets.first,source != target
        else { throw AccountLedgerError.invalid("请明确两个不同的账本账户，收入请选择到账账户。") }
        guard kind != "repayment" || (field(source,"accountType") == "asset" && field(target,"accountType") == "liability")
        else { throw AccountLedgerError.invalid("还款本金需要资金账户和信用卡负债账户。") }
        let currency = field(root,"currency")
        let line = Line(item: LedgerSpending(label: label,amount: amount),category: target,minor: try AccountLedgerContract.parseAmount(amount,currency: currency))
        let matches = try similar(date,[line],kind)
        var draft = Draft(root: root,account: source,date: date,lines: [line],similar: matches)
        draft.action = kind
        current = draft
        var text = [field(root,"name"),date,label+" "+amount+" "+currency].joined(separator: " · ")
        text += "\n"+field(source,"name")+" → "+field(target,"name")+" · 只记账，不发起付款。不计入净支出。"
        if !matches.isEmpty { text += "\n当天有同额记录，请核对后回复「确实两笔」。" }
        return Reply(text: text,token: draft.token)
    }

    func respond(_ input: String,account: String,token: String?) throws -> Reply {
        try service.store.inContext(expected: owner) {
            var raw = input.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。")))
            if ["确认","好","可以","对","确实两笔"].contains(raw) { return try confirm(token,duplicate: raw == "确实两笔") }
            let yesterday = raw.hasPrefix("昨晚") || raw.hasPrefix("昨天")
            if yesterday || raw.hasPrefix("今天") { raw = String(raw.dropFirst(2)) }
            let old = current
            let last = receipt?.1.ids ?? []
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
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let now = Date()
            var date = formatter.string(from: yesterday ? (calendar.date(byAdding: .day,value: -1,to: now) ?? now) : now)
            if let reply = try movement(raw,root,date,account) { return reply }
            if !yesterday,let old,old.valid,old.original == nil,old.account != nil,
               ["改为","改成","先别记","换成","不记了"].contains(where: { raw.contains($0) }) { date = old.date }
            if let change = captures(#"(?:刚才那顿)?(更正|撤销|分摊收回|朋友转我|退款)(刚才那笔|刚才|第[一二三四五六七八九]笔|[一-龥]*?)(?:改为|改成|为)?\s*([0-9]+(?:\.[0-9]{1,2})?)?元?了?"#,raw) {
                return try previewChange(change,root,account,date,last)
            }
            let (first,end) = month(date)
            if let query = captures(#"(?:这月|这个月|本月)?([一-龥]*?)(?:还能花多少|还剩多少)[？?]?"#,raw) {
                return try remaining(first,end,query[0],currency)
            }
            if raw.hasPrefix("多加") || raw.hasPrefix("加") || raw.hasPrefix("上月") {
                return Reply(text: "想改哪个月的哪项预算？例如「本月餐饮预算多加200」。")
            }
            if let parts = captures(#"(试算)?(?:本月|这个月)?([一-龥]+?)预算(多加|增加|改成|改为|增至)\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,raw) {
                return try adjust(parts,root,date)
            }
            if ["这个月花了多少","本月支出","查账"].contains(raw) {
                let summary = try service.summary(bookID: book,from: first,toExclusive: end)
                return Reply(text: first+" 起本月已记净支出 "+ledgerMoney(field(summary,"expenseMinor"),currency)+" "+currency+"，仅含已纳入流水。")
            }
            let extra = captures(#"([一-龥]+)单算[，,]?(?:给它|另加|划出)\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,raw)
            let prior = old.flatMap { extra != nil && $0.valid && $0.account == nil && $0.plan == nil && $0.date == date && $0.lines.count == 1 ? $0 : nil }
            let suffix = "，到八成提醒我"
            let alert = raw.hasSuffix(suffix) || prior?.alert == true
            let source = prior?.lines.first.map { $0.item.label+"预算"+$0.item.amount } ?? (raw.hasSuffix(suffix) ? String(raw.dropLast(suffix.count)) : raw)
            let budget = captures(#"(?:这个月|本月)?([一-龥]{1,12}?)(?:预算|控制在)\s*([0-9]+(?:\.[0-9]{1,2})?)元?"#,source)
            let previous = old.flatMap { $0.valid && $0.original == nil && $0.action.isEmpty && $0.date == date && $0.account != nil ? $0.lines.map(\.item) : nil } ?? []
            var items = try budget.map { [LedgerSpending(label: $0[0],amount: $0[1])] } ?? LedgerSpending.parse(raw,previous: previous)
            if let extra,let base = prior?.lines.first {
                if raw.contains("划出") {
                    let part = try AccountLedgerContract.minor(AccountLedgerContract.parseAmount(extra[1],currency: currency))
                    let left = try AccountLedgerContract.minor(base.minor)-part
                    guard left > 0 else { throw AccountLedgerError.invalid("划出金额需小于原额度。") }
                    items = [LedgerSpending(label: base.item.label,amount: ledgerMoney(NSDecimalNumber(decimal: left).stringValue,currency))]
                }
                items.append(LedgerSpending(label: extra[0],amount: extra[1]))
            }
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
                var line = Line(item: item,category: category,minor: try AccountLedgerContract.parseAmount(item.amount,currency: currency))
                if !item.funding.isEmpty {
                    let candidates = accounts.filter { field($0,"name") == item.funding && field($0,"id") != book+"_receivable" && ["asset","liability"].contains(field($0,"accountType")) }
                    guard candidates.count == 1 else { throw AccountLedgerError.invalid("无法唯一匹配付款账户，请核对账户名称。") }
                    line.payment = candidates.first
                }
                return line
            }
            let matches: Set<String> = budget == nil ? try similar(date,lines) : []
            if budget != nil {
                guard Set(lines.map { field($0.category,"id") }).count == lines.count else { throw AccountLedgerError.invalid("请先将两项分成不同分类。") }
                for line in lines {
                    guard try monthlyPlans(first,end,field(line.category,"id")).isEmpty else { throw AccountLedgerError.invalid("这个分类已有当月预算，请在预算详情核对后修改。") }
                }
            }
            var draft = Draft(root: root,account: funding,date: date,lines: lines,similar: matches)
            draft.alert = alert && budget != nil
            var text = field(root,"name")+" · "
            text += funding.map { date+" · 支出 · "+field($0,"name") } ?? (first+" 至 "+end+"（不含）· 新建预算")
            var total = Decimal.zero
            for line in lines {
                total += try AccountLedgerContract.minor(line.minor)
                text += "\n"+line.item.label+" · "+field(line.category,"name")+" "+line.item.amount+" "+currency
                if let payment = line.payment { text += " · 改用 "+field(payment,"name") }
            }
            if lines.count > 1 { text += "\n共 \(lines.count) 笔 "+ledgerMoney(NSDecimalNumber(decimal: total).stringValue,currency)+" "+currency }
            if !matches.isEmpty { text += "\n当天已有同金额支出，请核对流水。确需另记请回复「确实两笔」。" }
            if draft.alert,let first = lines.first { text += "\n先保存预算，再单独确认「"+field(first.category,"name")+"」的提醒。" }
            current = draft
            return Reply(text: text,token: draft.token,transferable: budget == nil && matches.isEmpty)
        }
    }

    func handoff(_ token: String) throws -> SharedLedgerDraft {
        guard let d = current,d.token == token,d.valid,let funding = d.account,d.original == nil,
              d.action.isEmpty,d.similar.isEmpty else { throw AccountLedgerError.invalid("请重新预览。") }
        let seconds = 899-d.created.duration(to: .now).components.seconds
        guard seconds > 0 else { throw AccountLedgerError.invalid("草案已过期。") }
        var revisions: Row = [:]
        var rows: [Row] = []
        for (i,line) in d.lines.enumerated() {
            let payment = line.payment ?? funding
            for row in [line.category,payment] { revisions[field(row,"id")] = row["revisionId"] }
            let entries = [(field(line.category,"id"),line.minor),(field(payment,"id"),"-"+line.minor)]
            rows.append(service.transaction(id: "tx_"+token+"_"+String(i),bookID: book,kind: "expense",date: d.date,note: line.item.label,entries: entries))
        }
        let meta: Row = ["id":.string(token),"book":.string(book),"revision":.string(field(d.root,"revisionId")),
                         "accounts":.object(revisions),"count":.number(Double(rows.count))]
        let draft = SharedLedgerDraft(id: token,meta: meta,lines: rows,lifetime: seconds)
        _ = try draft.review(service,owner: owner,book: book)
        current = nil
        return draft
    }

    private func confirm(_ token: String?,duplicate: Bool) throws -> Reply {
        if let receipt,token == nil || receipt.0 == token { return receipt.1 }
        guard let d = current,d.token == token,d.valid else { throw AccountLedgerError.invalid("草案已变更或过期，请重新预览。") }
        guard d.similar.isEmpty || duplicate else { throw AccountLedgerError.invalid("请先核对同金额支出。") }
        var ids: [String] = []
        var alertBudget = ""
        try service.store.transaction {
            let saved = try d.lines.indices.compactMap { i in
                try service.store.dialogueReceipt(requestID: d.original == nil ? d.token+"_"+String(i) : d.token)
            }
            if !saved.isEmpty {
                guard saved.count == d.lines.count,saved.allSatisfy({ field($0,"bookId") == book })
                else { throw AccountLedgerError.invalid("回执不完整，请核对流水。") }
                if d.account != nil { ids = saved.map { field($0,"id") } }
                if let original = d.original,!ids.contains(field(original,"id")) { ids.append(field(original,"id")) }
                if d.alert,let first = saved.first { alertBudget = field(first,"id") }
                return
            }
            guard try service.store.get(collection: "finance_books",id: book) == d.root else { throw AccountLedgerError.invalid("账本已变化。") }
            for row in d.lines.map(\.category) + d.lines.compactMap(\.payment) + [d.account].compactMap({ $0 }) {
                guard try service.store.get(collection: "finance_accounts",id: field(row,"id")) == row else { throw AccountLedgerError.invalid("账户或分类有变化，请重新预览。") }
            }
            if var original = d.original,let funding = d.account,let line = d.lines.first {
                let id = field(original,"id")
                guard try service.store.get(collection: "finance_transactions",id: id) == original,
                      try linkedRows(id) == d.linked,try impact(d.date,line.category,d.delta,field(d.root,"currency")) == d.impact
                else { throw AccountLedgerError.invalid("流水或预算已变化，请重新核对。") }
                let revision = field(original,"revisionId")
                let category = field(line.category,"id"),account = field(funding,"id")
                switch d.action {
                case "撤销": try service.void(id: id,expectedRevision: revision,requestID: d.token)
                case "更正":
                    let change = service.transaction(id: id,bookID: book,kind: "expense",date: d.date,note: line.item.label,entries: [(category,line.minor),(account,"-"+line.minor)])
                    original["parentRevisionId"] = .string(revision)
                    original["revisionId"] = .string(d.token)
                    original["entries"] = change["entries"]
                    try service.submit(original,requestID: d.token)
                default:
                    let shared = d.action != "退款"
                    let tx = try service.record(bookID: book,kind: "refund",amount: line.item.amount,from: category,to: account,date: d.date,note: shared ? "分摊收回" : "退款",requestID: d.token,originalID: id,sharedCost: shared)
                    ids.append(field(tx,"id"))
                }
                ids.append(id)
                return
            }
            let kind = d.action.isEmpty ? "expense" : d.action
            if d.account != nil,try similar(d.date,d.lines,kind) != d.similar { throw AccountLedgerError.invalid("流水有变化，请重新预览。") }
            for (i,line) in d.lines.enumerated() {
                let request = d.token+"_"+String(i)
                let category = field(line.category,"id")
                if let funding = d.account {
                    let tx = try service.record(bookID: book,kind: kind,amount: line.item.amount,from: field(line.payment ?? funding,"id"),to: category,date: d.date,note: line.item.label,requestID: request)
                    ids.append(field(tx,"id"))
                } else {
                    let (first,end) = month(d.date)
                    if let plan = d.plan {
                        let id = field(plan,"id")
                        let view = try service.budgetPreview(bookID: book,id: id,limit: 1)
                        guard try monthlyPlans(first,end,category) == [plan],field(view,"remainingMinor") == d.remaining
                        else { throw AccountLedgerError.invalid("预算依据变化，请重新预览。") }
                        _ = try service.updateBudget(bookID: book,id: id,name: field(plan,"name"),categoryID: category,from: first,toExclusive: end,limitMinor: line.minor,expectedRevisionID: field(plan,"revisionId"),requestID: request)
                        continue
                    }
                    guard try monthlyPlans(first,end,category).isEmpty else { throw AccountLedgerError.invalid("当月预算已变化，请重新核对。") }
                    let saved = try service.createBudget(bookID: book,name: field(line.category,"name"),currency: field(d.root,"currency"),categoryID: category,from: first,toExclusive: end,limitMinor: line.minor,requestID: request)
                    if d.alert && i == 0 { alertBudget = field(saved,"id") }
                }
            }
        }
        current = nil
        let reply = Reply(text: d.original != nil ? "已更新，修订及关联流水可核对。待同步。" : ids.isEmpty ? "本月预算已保存在本机，待同步。" : "已记在本机，待同步。共 \(ids.count) 笔。",ids: ids,alertBudget: alertBudget)
        receipt = (d.token,reply)
        return reply
    }
}
