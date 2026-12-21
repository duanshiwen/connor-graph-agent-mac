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
    var goal: Goal?
}

struct PlanIntent: Sendable {
    let mutation: Mutation
    let detail: String

    init(_ data: Data, names: BookingIntent.Aliases, grant: PlanAuthority, device: String, journal: Journal) throws {
        try PostingDigests.checkStringObject(data)
        guard let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              Set(root.keys)==["tool","arguments"],root["tool"] as? String=="finance.plan.prepare",
              let args=root["arguments"] as? [String:Any],Set(args.keys)==["expected_revision","kind","fields"],
              let version=args["expected_revision"] as? String,BookingIntent.validID(version),version==names.revision,
              let fields=args["fields"] as? [String:String],fields["book_id"]==names.book,BookingIntent.validID(names.book)
        else { throw FinanceError.invalid }
        let currency=journal.ledger.currency
        let keys=Set(fields.keys)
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
