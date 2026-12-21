import Foundation

// Trusted host fields are never decoded from the model request.
struct PlanAuthority: Sendable {
    let budgets: Bool
    var expense: String?
    var through: String?
    var device: String?
    struct Goal: Sendable {
        let statement, account, name: String
        let parent: Int?
    }
    struct Principal:Sendable { let statement,account,funding:String }
    var liability:Principal?
    var goal: Goal?
    struct RulePermission:Sendable { let funding:String; let parent:String? }
    var rule:RulePermission?
    enum Reference:Sendable {
        case scenario(String,CashScenarioRevision)
        case report(String,MonthReport.Inputs)
    }
    var reference:Reference?
}

struct PlanIntent: Sendable {
    let mutation: Mutation
    let detail: String

    init(_ data: Data, names: BookingIntent.Aliases, grant: PlanAuthority, device: String, journal: Journal) throws {
        try PostingDigests.checkStringObject(data,rulePriority:grant.rule != nil)
        guard let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              Set(root.keys)==["tool","arguments"],root["tool"] as? String=="finance.plan.prepare",
              let args=root["arguments"] as? [String:Any],Set(args.keys)==["expected_revision","kind","fields"],
              let version=args["expected_revision"] as? String,BookingIntent.validID(version),version==names.revision,
              let object=args["fields"] as? [String:Any],object["book_id"] as? String==names.book,BookingIntent.validID(names.book)
        else { throw FinanceError.invalid }
        let currency=journal.ledger.currency
        if let permission=grant.rule {
            guard args["kind"] as? String=="rule",grant.device==device,!grant.budgets,grant.expense==nil,
                  grant.through==nil,grant.goal==nil,grant.reference==nil,grant.liability==nil,permission.funding != "*",
                  names.funding.values.contains(permission.funding),journal.preferenceHistory.first?.id==permission.parent,
                  Set(object.keys)==["book_id","rule"],let row=object["rule"] as? [String:Any],
                  Set(row.keys)==["merchant","category_id","priority"],let merchant=row["merchant"] as? String,
                  !merchant.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  let alias=row["category_id"] as? String,BookingIntent.validID(alias),let category=names.categories[alias],
                  let priority=row["priority"] as? Int,(1...9999).contains(priority) else { throw FinanceError.invalid }
            var prefs=journal.preferences
            prefs.rules.append(.init(merchant:merchant,funding:permission.funding,category:category,priority:priority))
            try prefs.validate(in:journal)
            let revision=PreferenceRevision(action:.replace,parent:permission.parent,snapshot:prefs)
            mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,changes:[],preferences:revision)
            detail="新增商户建议 · 精确匹配 \(merchant) · \(permission.funding) → \(category) · 优先级 \(priority)。保留原有 \(prefs.rules.count-1) 条规则，不自动记账。"
            return
        }
        guard let fields=object as? [String:String] else { throw FinanceError.invalid }
        let keys=Set(fields.keys)
        if let debt=grant.liability {
            guard args["kind"] as? String=="liability",keys==["book_id","account_id","principal_minor","due_date"],
                  grant.device==device,!grant.budgets,grant.expense==nil,grant.through==nil,grant.goal==nil,grant.reference==nil,
                  let account=fields["account_id"],BookingIntent.validID(account),names.funding[account]==debt.account,
                  journal.ledger.accounts[debt.account] == .liability,journal.ledger.accounts[debt.funding] == .asset,
                  !journal.archived.contains(debt.account),!journal.archived.contains(debt.funding),
                  let check=journal.history[debt.statement]?.command.reconciliation,check.account==debt.account,check.matches(journal),
                  let due=fields["due_date"],validDate(due),due>=check.through,
                  let raw=fields["principal_minor"],let amount=Int64(raw),amount>0,String(amount)==raw
            else { throw FinanceError.invalid }
            let verified=try BalanceComparison(journal,account:debt.account,through:check.through,balance:check.balance)
            let latest=try BalanceComparison(journal,account:debt.account,through:"9999-12-31",balance:"0")
            var reserved=Decimal.zero
            for id in (journal.scheduleRequests ?? [:]).keys {
                guard let review=try journal.scheduleReview(id),review.stale.isEmpty else { throw FinanceError.stale }
                guard review.schedule.plan.target==debt.account else { continue }
                for payment in review.schedule.occurrences where payment.unpaid {
                    guard payment.due != due else { throw FinanceError.duplicate }
                    reserved+=Decimal(review.schedule.plan.minor)
                }
            }
            guard verified.difference==0,Decimal(amount)+reserved<=Decimal(min(verified.book,latest.book)) else { throw FinanceError.invalid }
            let plan=MonthlyPlan(id:"待还本金 "+financeID(),version:"1",anchor:due,through:due,currency:currency,
                                 minor:amount,funding:debt.funding,target:debt.account,reminderDevice:device,leadDays:0,recurrence:"once")
            let revision=try journal.scheduleRevision(PaymentSchedule(plan))
            mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,changes:[],schedule:revision)
            detail="单次本金计划 · \(debt.funding) → \(debt.account) · 到期 \(due) · \(amount) \(currency.rawValue) 最小单位\n" +
                "截至 \(check.through) 已核对欠款 \(verified.book) · 当前欠款 \(latest.book) · 其他待付 \(reserved)。仅本机提醒，不付款、不记账。"
            return
        }
        if let reference=grant.reference {
            guard grant.goal==nil,!grant.budgets,grant.expense==nil,grant.through==nil,grant.device==device
            else { throw FinanceError.denied }
            switch reference {
            case .scenario(let alias,let revision):
                let plan=revision.scenario
                guard args["kind"] as? String=="scenario",keys==["book_id","assumptions_ref"],
                      BookingIntent.validID(alias),fields["assumptions_ref"]==alias,plan.currency==currency
                else { throw FinanceError.denied }
                let projection=try plan.project()
                mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,changes:[],scenario:revision)
                var lines=["现金情景 \(plan.name) · \(currency.rawValue) 最小单位 · 期初 \(plan.opening)"]
                for (index,month) in plan.months.enumerated() {
                    let items=month.map { $0.kind.rawValue+" "+$0.amount+($0.settled ? " 已结算":" 未结算") }
                    lines.append("第 \(index+1) 月 · 结余 \(projection.balances[index]) · "+items.joined(separator:"、"))
                }
                detail=lines.joined(separator:"\n")+"\n仅保存假设，不产生账务流水。"
            case .report(let alias,var input):
                guard args["kind"] as? String=="report",keys==["book_id","evidence_ref"],
                      BookingIntent.validID(alias),fields["evidence_ref"]==alias else { throw FinanceError.denied }
                if input.dailyRates==nil { input.dailyRates=[] }
                let report=try journal.monthReport(input)
                mutation=try Mutation(requestID:report.id,bookID:journal.bookID,currency:currency,changes:[],report:report)
                let gaps=report.gaps.isEmpty ? "无缺项":report.gaps.joined(separator:"、")
                let prior=input.previous.map { "保留旧版 "+$0 } ?? "新增首版"
                detail="冻结月报 \(input.month) · \(currency.rawValue) 最小单位 · \(report.evidence.count) 笔依据\n" +
                    "收入 \(report.statement.income) · 净消费 \(report.statement.expense) · \(gaps)\n" +
                    prior+"，仅保存到本机。"
            }
            return
        }
        if let goal=grant.goal {
            guard args["kind"] as? String=="goal",!grant.budgets,grant.expense==nil,grant.through==nil,
                  device==grant.device,keys==["book_id","target_minor","due_date"],
                  let check=journal.history[goal.statement]?.command.reconciliation,check.account==goal.account,
                  let due=fields["due_date"],validDate(due),due>=check.through,
                  let raw=fields["target_minor"],let target=Int64(raw),String(target)==raw,target>0,
                  try BalanceComparison(journal,account:goal.account,through:check.through,balance:check.balance).book>0
            else { throw FinanceError.invalid }
            let previous=journal.savingsReview(account:goal.account).history.last
            guard previous?.revision==goal.parent,previous==nil || previous?.statement==goal.statement else { throw FinanceError.stale }
            let existing=previous?.goals ?? []
            let added=SavingsGoal(id:financeID(),name:goal.name,target:target,allocated:0,due:due)
            mutation=try journal.savingsMutation(statement:goal.statement,goals:existing+[added])
            detail="新增储蓄目标 \(goal.name) · \(goal.account) · 核对日 \(check.through) · 到期 \(due)\n" +
                "目标 \(target) \(currency.rawValue) 最小单位 · 初始分配 0 · 保留原有 \(existing.count) 项及已分配金额。不转账、不记账。"
            return
        }
        switch args["kind"] as? String {
        case "budget":
            let carry=fields["carry"] ?? "none"
            guard grant.budgets,keys.isSubset(of:["book_id","from","to_exclusive","cap_minor","category_id","carry"]),
                  let start=fields["from"],let end=fields["to_exclusive"],validDate(start),validDate(end),
                  start.hasSuffix("-01"),end.hasSuffix("-01"),carry=="positive" || carry=="none",
                  let cap=fields["cap_minor"],let amount=Int64(cap),String(amount)==cap,amount>0
            else { throw FinanceError.invalid }
            func month(_ day:String) throws -> Int {
                guard let y=Int(day.prefix(4)),let m=Int(day.dropFirst(5).prefix(2)) else { throw FinanceError.invalid }
                return y*12+m
            }
            let count=try month(end)-month(start)
            guard (1...120).contains(count) else { throw FinanceError.invalid }
            var category="*"
            if let id=fields["category_id"] {
                guard BookingIntent.validID(id),let mapped=names.categories[id],mapped != "*",
                      !journal.archived.contains(mapped),journal.ledger.accounts[mapped] == .expense
                else { throw FinanceError.invalid }
                category=mapped
            }
            let plan=BudgetPlan(id:financeID(),category:category,from:start,limits:Array(repeating:cap,count:count),
                                carry:carry=="positive",threshold:80)
            mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,
                                  changes:[],budget:journal.budgetRevision(plan.budget()))
            detail="新增\(category=="*" ? "总预算" : category+" 分类预算") · 每月 \(cap) \(currency.rawValue) 最小单位\n" +
                "\(start) 至 \(end)（不含）· \(count) 期 · 提醒 80% · " + (plan.carry ? "仅结转正余额" : "不结转")
        case "schedule":
            let frequencies=["once":"一次","weekly":"每周","monthly":"每月","yearly":"每年"]
            guard keys==["book_id","account_id","next_due","expected_minor","recurrence"],
                  let target=grant.expense,let through=grant.through,device==grant.device,
                  let id=fields["account_id"],BookingIntent.validID(id),let funding=names.funding[id],
                  !journal.archived.contains(funding),!journal.archived.contains(target),
                  journal.ledger.accounts[funding] == .asset,journal.ledger.accounts[target] == .expense,
                  let due=fields["next_due"],validDate(due),validDate(through),due<=through,
                  let a=Int(due.prefix(4)),let b=Int(through.prefix(4)),
                  let m=Int(due.dropFirst(5).prefix(2)),let n=Int(through.dropFirst(5).prefix(2)),
                  (b-a)*12+n-m<120,
                  let raw=fields["expected_minor"],let value=Int64(raw),String(value)==raw,value>0,
                  let period=fields["recurrence"],let label=frequencies[period]
            else { throw FinanceError.invalid }
            let plan=MonthlyPlan(id:"待付款计划 "+financeID(),version:"1",anchor:due,through:through,currency:currency,
                                 minor:value,funding:funding,target:target,reminderDevice:device,leadDays:0,recurrence:period)
            let schedule=try PaymentSchedule(plan)
            mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:currency,changes:[],
                                  schedule:journal.scheduleRevision(schedule))
            detail="新增待付款计划 · \(funding) → \(target) · \(label) \(value) \(currency.rawValue) 最小单位\n" +
                "本机提醒，提前 0 天 · 截至 \(through) · \(schedule.occurrences.count) 期。不会自动付款或记账。\n" +
                schedule.occurrences.map(\.due).joined(separator:"、")
        default: throw FinanceError.invalid
        }
    }
}
