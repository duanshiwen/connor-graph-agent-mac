import Foundation

#if FINANCE_ISOLATED_TESTS
import CryptoKit

struct LocalReminderDates:Sendable,Equatable {
    let prefix:String
    let requests:[String:Date]
    init(journal:Journal,device:String,key:SymmetricKey,now:Date) throws {
        guard let zone=TimeZone(identifier:journal.ledger.timezone) else { throw FinanceError.invalid }
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=zone
        func opaque(_ fields:[String]) throws -> String {
            let bytes=try JSONEncoder().encode(fields)
            return HMAC<SHA256>.authenticationCode(for:bytes,using:key).prefix(16).map { String(format:"%02x",$0) }.joined()
        }
        let group=try opaque(["reminder-v1",device,journal.bookID])+"."
        var output=[String:Date]()
        for id in (journal.scheduleRequests ?? [:]).keys {
            guard let review=try journal.scheduleReview(id),review.schedule.plan.reminderDevice==device else { continue }
            let plan=review.schedule.plan
            for due in review.schedule.occurrences where due.unpaid && !due.notified {
                let parts=due.due.split(separator:"-").compactMap { Int($0) }
                guard parts.count==3,let day=calendar.date(from:DateComponents(year:parts[0],month:parts[1],day:parts[2],hour:9)),
                      let at=calendar.date(byAdding:.day,value:-plan.leadDays,to:day) else { throw FinanceError.invalid }
                if at>now { output[group+(try opaque([plan.id,due.due,String(plan.leadDays)]))]=at }
            }
        }
        prefix=group
        requests=output
    }
}
#endif

struct MonthlyPlan: Codable, Sendable, Equatable {
    let id, version, anchor, through: String
    let currency: Currency
    let minor: Int64
    let funding, target, reminderDevice: String
    let leadDays: Int
    var recurrence: String? = nil

    func dates() throws -> [String] {
        guard !id.isEmpty, let v = Int64(version), v > 0, String(v) == version,
              validDate(anchor), validDate(through), anchor <= through, minor > 0,
              !reminderDevice.isEmpty, (0...365).contains(leadDays),
              let year = Int(anchor.prefix(4)), let month = Int(anchor.dropFirst(5).prefix(2)),
              let day = Int(anchor.suffix(2)) else { throw FinanceError.invalid }
        if recurrence == "once" { return [anchor] }
        var result = [String]()
        if recurrence == "weekly" {
            var calendar = Calendar(identifier:.iso8601)
            calendar.timeZone = TimeZone(secondsFromGMT:0)!
            guard let first = calendar.date(from:DateComponents(year:year,month:month,day:day)) else { throw FinanceError.invalid }
            var current = first
            while true {
                let parts = calendar.dateComponents([.era,.year,.month,.day],from:current)
                guard let y=parts.year, let m=parts.month, let d=parts.day, parts.era == 1, y <= 9999 else { break }
                let value=String(format:"%04d-%02d-%02d",y,m,d)
                if value > through { break }
                result.append(value)
                guard result.count<=4096,let next=calendar.date(byAdding:.day,value:7,to:current) else { throw FinanceError.invalid }
                current=next
            }
            guard result.first==anchor else { throw FinanceError.invalid }
            return result
        }
        guard recurrence==nil || recurrence=="monthly" || recurrence=="yearly" else { throw FinanceError.invalid }
        var offset = year * 12 + month - 1
        while offset < 10_000 * 12 {
            let date = try FinanceAnalysis.dueDate(year: offset / 12, month: offset % 12 + 1, anchor: day)
            if date > through { break }
            result.append(date)
            offset += recurrence == "yearly" ? 12 : 1
        }
        return result
    }
}

struct PaymentSchedule: Codable, Sendable, Equatable {
    struct Identity: Hashable, Codable, Sendable {
        let plan, version, original: String
    }
    struct Due: Codable, Sendable, Equatable {
        let id: Identity
        var due: String
        var skipped = false
        var matched: String?
        var notified = false
        var unpaid: Bool { !skipped && matched == nil }
    }
    enum Action: Sendable {
        case match(String), unmatch, postpone(String), skip
    }

    let plan: MonthlyPlan
    private(set) var occurrences: [Due]

    init(_ plan: MonthlyPlan) throws {
        self.plan = plan
        occurrences = try plan.dates().map {
            Due(id: Identity(plan: plan.id, version: plan.version, original: $0), due: $0)
        }
    }

    func validate(in journal: Journal) throws {
        guard plan.currency == journal.ledger.currency, journal.ledger.accounts[plan.funding] == .asset,
              let kind = journal.ledger.accounts[plan.target], kind == .expense || kind == .liability,
              try plan.dates() == occurrences.map({ $0.id.original }) else { throw FinanceError.invalid }
        var used = Set<String>()
        for occurrence in occurrences {
            guard occurrence.id.plan == plan.id, occurrence.id.version == plan.version,
                  validDate(occurrence.due), occurrence.due >= occurrence.id.original else { throw FinanceError.invalid }
            if let id = occurrence.matched {
                guard !occurrence.skipped, used.insert(id).inserted else { throw FinanceError.duplicate }
                try validateMatch(id, in: journal)
            }
        }
    }

    private func validateMatch(_ id: String, in journal: Journal) throws {
        let ledger = journal.ledger
        guard let tx = ledger.transactions.first(where: { $0.id == id }), tx.original_tx_id == nil else {
            throw FinanceError.stale
        }
        try tx.validate(ledger.accounts)
        let payment = tx.entries.filter { $0.account == plan.funding }
        guard payment.count == 1, payment[0].amount == -plan.minor,
              tx.entries.contains(where: { $0.account == plan.target }),
              tx.entries.filter({ $0.account != plan.funding }).allSatisfy({
                  $0.amount > 0 && ($0.account == plan.target ||
                      (ledger.accounts[plan.target] == .liability && ledger.accounts[$0.account] == .expense))
              }) else { throw FinanceError.invalid }
    }

    mutating func apply(_ action: Action, original: String, in journal: Journal) throws {
        guard let i = occurrences.firstIndex(where: { $0.id.original == original }) else { throw FinanceError.invalid }
        var next = self
        switch action {
        case .match(let id):
            guard occurrences[i].unpaid else { throw FinanceError.stale }
            next.occurrences[i].matched = id
        case .unmatch:
            guard occurrences[i].matched != nil else { throw FinanceError.stale }
            next.occurrences[i].matched = nil
        case .postpone(let day):
            guard occurrences[i].unpaid, validDate(day), day > occurrences[i].due else { throw FinanceError.invalid }
            next.occurrences[i].due = day
        case .skip:
            guard occurrences[i].unpaid else { throw FinanceError.stale }
            next.occurrences[i].skipped = true
        }
        try next.validate(in: journal)
        self = next
    }

    func unpaid(month: String? = nil) throws -> Int64 {
        let count = occurrences.filter { $0.unpaid && (month == nil || String($0.due.prefix(7)) == month) }.count
        return try checked(Decimal(plan.minor) * Decimal(count))
    }

    func dueCards(on day: String) throws -> [Due] {
        guard validDate(day) else { throw FinanceError.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard let today = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2])),
              let end = calendar.date(byAdding: .day, value: plan.leadDays, to: today) else { throw FinanceError.invalid }
        let until = calendar.dateComponents([.year, .month, .day], from: end)
        let cutoff = String(format: "%04d-%02d-%02d", min(9999, until.year!), until.month!, until.day!)
        return occurrences.filter { $0.unpaid && $0.due <= cutoff }
    }

    mutating func reminders(on day: String, device: String, allowed: Bool) throws -> [Identity] {
        guard allowed, plan.reminderDevice == device else { return [] }
        let ids = try dueCards(on: day).filter { !$0.notified && $0.due >= day }.map(\.id)
        let selected = Set(ids)
        for i in occurrences.indices where selected.contains(occurrences[i].id) {
            occurrences[i].notified = true
        }
        return ids
    }
}

extension FinanceAnalysis {
    static func monthlyBudget(cap: Int64, spent: [Int64], carryPositive: Bool = false) throws -> [Int64] {
        var result = [Int64]()
        for amount in spent {
            result.append(try budget(cap: cap, prior: carryPositive ? result.last : nil, spent: amount))
        }
        return result
    }
}

struct RecurringExpense: Identifiable, Equatable, Sendable {
    struct Group: Hashable, Sendable {
        let merchant:Data
        let funding,category:String
        let minor:Int64
    }
    let key:Group
    let cadence,next:String
    let ids,versions:[String]
    var id:String { ids[0] }
    var merchant:String { String(decoding:key.merchant,as:UTF8.self) }
    var period:String { cadence=="weekly" ? "每周" : cadence=="yearly" ? "每年":"每月" }

    static func suggestions(in journal:Journal) throws -> [RecurringExpense] {
        var blocked=Set(journal.ledger.transactions.compactMap(\.original_tx_id))
        for plan in (journal.scheduleRequests ?? [:]).keys {
            guard let previous=try journal.scheduleReview(plan) else { throw FinanceError.corrupt }
            blocked.formUnion(previous.schedule.occurrences.compactMap(\.matched))
        }
        var groups=[Group:[Posting]]()
        for row in journal.ledger.transactions {
            guard row.original_tx_id==nil,!blocked.contains(row.id),let merchant=row.privateMerchant,
                  row.entries.count==2,let expense=row.entries.first(where:{ $0.amount>0 }),
                  let funding=row.entries.first(where:{ $0.amount<0 }),
                  journal.ledger.accounts[expense.account] == .expense,journal.ledger.accounts[funding.account] == .asset,
                  !journal.archived.contains(expense.account),!journal.archived.contains(funding.account) else { continue }
            let key=Group(merchant:Data(merchant.utf8),funding:funding.account,category:expense.account,minor:expense.amount)
            groups[key,default:[]].append(row)
        }
        var result=[RecurringExpense]()
        for (key,items) in groups where items.count>=3 {
            let recent=items.sorted { $0.business_date>$1.business_date }.prefix(4)
            guard Set(recent.map(\.business_date)).count==recent.count else { continue }
            let rows=Array(recent.prefix(3).reversed())
            let start=rows[0].business_date
            guard let year=Int(start.prefix(4)),year<=9996 else { continue }
            for cadence in ["weekly","monthly","yearly"] {
                let through=cadence=="yearly" ? String(year+3)+"-12-31":String(year+1)+"-12-31"
                let probe=MonthlyPlan(id:"probe",version:"1",anchor:start,through:through,currency:journal.ledger.currency,
                    minor:key.minor,funding:key.funding,target:key.category,reminderDevice:"local",leadDays:0,recurrence:cadence)
                let dates=try probe.dates()
                guard dates.count>=4,Array(dates.prefix(3))==rows.map(\.business_date) else { continue }
                let versions=rows.compactMap { journal.heads[$0.id] }
                guard versions.count==3 else { throw FinanceError.corrupt }
                result.append(Self(key:key,cadence:cadence,next:dates[3],ids:rows.map(\.id),versions:versions))
                break
            }
        }
        return result.sorted { ($0.next,$0.id)<($1.next,$1.id) }
    }

    func prepare(in journal:Journal,through:String,device:String) throws -> PaymentSchedule {
        guard validDate(through),through>=next,try Self.suggestions(in:journal).contains(self),
              let first=journal.ledger.transactions.first(where:{ $0.id==id }) else { throw FinanceError.stale }
        let plan=MonthlyPlan(id:financeID(),version:"1",anchor:first.business_date,through:through,
            currency:journal.ledger.currency,minor:key.minor,funding:key.funding,target:key.category,
            reminderDevice:device,leadDays:0,recurrence:cadence)
        var schedule=try PaymentSchedule(plan)
        guard (4...522).contains(schedule.occurrences.count) else { throw FinanceError.invalid }
        for (i,tx) in ids.enumerated() {
            let day=schedule.occurrences[i].id.original
            try schedule.apply(.match(tx),original:day,in:journal)
        }
        return schedule
    }
}

struct ScheduledPayment: Codable, Equatable, Sendable {
    let original, operation: String
    let revision: Int
    let separate: Bool
    var interest: Entry? = nil
    var fee: Entry? = nil
    var reversed: String? = nil
}

// Keep the immutable payment snapshot off the stack in journal previews and replay.
final class ScheduleRevision: Codable, Equatable, Sendable {
    let paid: ScheduledPayment?
    let previous: String?
    let schedule: PaymentSchedule
    let postingHeads: [String: String]

    init(paid: ScheduledPayment? = nil, previous: String?, schedule: PaymentSchedule, postingHeads: [String:String]) {
        self.paid = paid
        self.previous = previous
        self.schedule = schedule
        self.postingHeads = postingHeads
    }

    func recording(_ payment: ScheduledPayment) -> ScheduleRevision {
        ScheduleRevision(paid:payment, previous:previous, schedule:schedule, postingHeads:postingHeads)
    }

    static func == (lhs: ScheduleRevision, rhs: ScheduleRevision) -> Bool {
        lhs.paid == rhs.paid && lhs.previous == rhs.previous && lhs.schedule == rhs.schedule &&
            lhs.postingHeads == rhs.postingHeads
    }
}

struct ScheduleReview: Sendable {
    let schedule: PaymentSchedule
    let stale: Set<PaymentSchedule.Identity>
}

extension PaymentSchedule {
    fileprivate mutating func invalidate(_ i: Int) { occurrences[i].matched = nil }
}

extension Journal {
    func scheduleReview(_ id: String) throws -> ScheduleReview? {
        guard let request = scheduleRequests?[id] else { return nil }
        guard let revision = history[request]?.command.schedule,
              revision.schedule.plan.id == id else { throw FinanceError.corrupt }
        var schedule = revision.schedule
        var stale = Set<PaymentSchedule.Identity>()
        for (i, item) in schedule.occurrences.enumerated() {
            guard let tx = item.matched else { continue }
            if heads[tx] == nil || heads[tx] != revision.postingHeads[tx] {
                schedule.invalidate(i)
                stale.insert(item.id)
            }
        }
        try schedule.validate(in: self)
        return ScheduleReview(schedule: schedule, stale: stale)
    }

    func reversiblePayment(plan id: String, original: String) -> Posting? {
        guard let first = scheduleRequests?[id], let schedule = history[first]?.command.schedule,
              let tx = schedule.schedule.occurrences.first(where: { $0.id.original == original })?.matched,
              let head = heads[tx], !ledger.transactions.contains(where: { $0.original_tx_id == tx }),
              claimRevisionID.flatMap({ history[$0]?.command.claims?.postingHeads[tx] }) == nil else { return nil }
        var request: String? = first
        var visited = Set<String>()
        while let key = request, visited.insert(key).inserted {
            guard let op = history[key], let revision = op.command.schedule, revision.schedule.plan.id == id,
                  revision.postingHeads[tx] == head,
                  revision.schedule.occurrences.first(where: { $0.id.original == original })?.matched == tx
            else { return nil }
            if op.id == head {
                guard revision.paid?.original == original, revision.paid?.operation == head,
                      let row = op.command.changes.first?.replacement, row.id == tx else { return nil }
                return row
            }
            request = revision.previous
        }
        return nil
    }

    func reversePayment(plan id: String, original: String, request: String = financeID(),
                        operation: String = financeID()) throws -> Mutation {
        guard let review = try scheduleReview(id), review.stale.isEmpty,
              let row = reversiblePayment(plan: id, original: original),
              UUID(uuidString: operation)?.uuidString.lowercased() == operation,
              history[request] == nil, !history.values.contains(where: { $0.id == operation }) else { throw FinanceError.stale }
        var schedule = review.schedule
        try schedule.apply(.unmatch, original: original, in: self)
        var command = Mutation(requestID: request, bookID: bookID, currency: ledger.currency,
                               changes: [Revision(txID: row.id, parent: heads[row.id], replacement: nil)])
        var staged = self
        _ = try staged.apply(command, sync: false, operationID: operation)
        let revision = try staged.scheduleRevision(schedule)
        let payment = ScheduledPayment(original: original, operation: operation, revision: history.count,
                                         separate: false, reversed: row.id)
        command.schedule = revision.recording(payment)
        return command
    }

    func paymentMutation(plan id: String, original: String, day: String, separate: Bool,
                         interest: Entry? = nil, fee: Entry? = nil,
                         request: String = financeID(), operation: String = financeID(),
                         transaction: String = financeID()) throws -> Mutation {
        guard let review = try scheduleReview(id), review.stale.isEmpty, validDate(day),
              UUID(uuidString: operation)?.uuidString.lowercased() == operation,
              UUID(uuidString: transaction)?.uuidString.lowercased() == transaction,
              heads[transaction] == nil, history[request] == nil,
              !history.values.contains(where: { $0.id == operation }) else { throw FinanceError.stale }
        var schedule = review.schedule
        let plan = schedule.plan
        let charges = [interest,fee].compactMap { $0 }
        var principal = plan.minor
        if !charges.isEmpty {
            guard ledger.accounts[plan.target] == .liability, ledger.accounts[plan.funding] == .asset,
                  Set(charges.map(\.account)).count == charges.count else { throw FinanceError.invalid }
            for charge in charges {
                guard ledger.accounts[charge.account] == .expense, !archived.contains(charge.account),
                      charge.amount > 0, charge.amount < principal else { throw FinanceError.invalid }
                principal -= charge.amount
            }
        }
        let lines = try [Entry(plan.target, principal)] + charges + [Entry(plan.funding, -plan.minor)]
        if !separate && ledger.transactions.contains(where: { row in
            row.business_date == day && row.original_tx_id == nil &&
            row.entries.contains { $0.account == plan.funding && $0.amount == -plan.minor } &&
            row.entries.contains { $0.account == plan.target && $0.amount > 0 }
        }) { throw FinanceError.duplicate }
        let posting = Posting(id: transaction, business_date: day, entries: lines)
        var command = Mutation(requestID: request, bookID: bookID, currency: ledger.currency,
                               changes: [Revision(txID: transaction, parent: nil, replacement: posting)])
        var staged = self
        _ = try staged.apply(command, sync: false, operationID: operation)
        try schedule.apply(.match(transaction), original: original, in: staged)
        let revision = try staged.scheduleRevision(schedule)
        let payment = ScheduledPayment(original: original, operation: operation, revision: history.count, separate: separate, interest: interest, fee: fee)
        command.schedule = revision.recording(payment)
        return command
    }

    func scheduleRevision(_ next: PaymentSchedule) throws -> ScheduleRevision {
        try next.validate(in: self)
        let id = next.plan.id
        let previous = scheduleRequests?[id]
        if let old = try scheduleReview(id)?.schedule {
            if old.plan.version == next.plan.version {
                guard old.plan == next.plan else { throw FinanceError.stale }
                for (prior, current) in zip(old.occurrences, next.occurrences) {
                    guard !prior.notified || current.notified else { throw FinanceError.stale }
                }
            } else {
                guard let prior = Int64(old.plan.version), let new = Int64(next.plan.version), new > prior else {
                    throw FinanceError.stale
                }
            }
        }
        let matches = Set(next.occurrences.compactMap(\.matched))
        var basis = [String: String]()
        for tx in matches {
            guard let head = heads[tx] else { throw FinanceError.stale }
            basis[tx] = head
        }
        for other in (scheduleRequests ?? [:]).keys where other != id {
            if let plan = try scheduleReview(other)?.schedule,
               !matches.isDisjoint(with: plan.occurrences.compactMap(\.matched)) { throw FinanceError.duplicate }
        }
        return ScheduleRevision(previous: previous, schedule: next, postingHeads: basis)
    }
}

struct MonthlyBudget: Codable, Sendable, Equatable {
    let id: String
    let firstMonth, lastMonth: String
    let expense: String?
    let cap: Int64
    let carryPositive: Bool
    var plan: BudgetPlan? = nil

    func remaining(in journal: Journal) throws -> [Int64] {
        if let plan {
            guard try plan.budget() == self else { throw FinanceError.invalid }
            return try plan.rows(in: journal.ledger).map(\.remaining)
        }
        if let expense, journal.ledger.accounts[expense] != .expense { throw FinanceError.invalid }
        guard !id.isEmpty, validDate(firstMonth + "-01"), validDate(lastMonth + "-01"),
              firstMonth <= lastMonth, cap >= 0 else { throw FinanceError.invalid }
        var spent = [String: Decimal]()
        for tx in journal.ledger.transactions {
            let month = String(tx.business_date.prefix(7))
            if month < firstMonth || month > lastMonth { continue }
            for entry in tx.entries where journal.ledger.accounts[entry.account] == .expense &&
                (expense == nil || expense == entry.account) {
                spent[month, default: 0] += Decimal(entry.amount)
            }
        }
        var month = firstMonth
        var amounts = [Int64]()
        while month <= lastMonth {
            amounts.append(try checked(spent[month] ?? 0))
            if month == lastMonth { break }
            guard let y = Int(month.prefix(4)), let m = Int(month.suffix(2)) else { throw FinanceError.invalid }
            month = String(format: "%04d-%02d", y + m / 12, m % 12 + 1)
        }
        return try FinanceAnalysis.monthlyBudget(cap: cap, spent: amounts, carryPositive: carryPositive)
    }
}

struct BudgetRevision: Codable, Sendable, Equatable {
    let budget: MonthlyBudget
    let previous: String?
    let remaining: [Int64]
    var ledgerRevision: Int? = nil
}

extension Journal {
    func budgetRevision(_ budget: MonthlyBudget) throws -> BudgetRevision {
        try validateBudgetRange(budget)
        return try BudgetRevision(budget: budget, previous: budgetRequests?[budget.id], remaining: budget.remaining(in: self),
                                  ledgerRevision: budget.plan == nil ? nil : history.count)
    }

    func currentBudget(_ id: String) throws -> BudgetRevision? {
        guard let request = budgetRequests?[id] else { return nil }
        guard let budget = history[request]?.command.budget?.budget, budget.id == id else { throw FinanceError.corrupt }
        return try budgetRevision(budget)
    }
}
