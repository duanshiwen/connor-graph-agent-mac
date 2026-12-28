import Foundation
/// Current evidence for explicit associations; never posts financial entries.
enum AccountLedgerOccurrenceProjection {
    typealias Record = [String: ConnorJSONValue]
    struct Snapshot { let book: Record; let plans: [Record]; let accounts: [Record]; let transactions: [Record]; let batches: [Record]; let sources: [Record]; let conflicts: [Record] }
    private static func canonical(_ digits: String) -> String { let value = String(digits.drop { $0 == "0" }); return value.isEmpty ? "0" : value }
    private static func compareUnsigned(_ a: String,_ b: String) -> Int { if a.utf8.count != b.utf8.count { return a.utf8.count < b.utf8.count ? -1 : 1 }; return a == b ? 0 : a < b ? -1 : 1 }
    private static func addUnsigned(_ a: String,_ b: String) -> String {
        let av = Array(a.utf8); let bv = Array(b.utf8); var i = av.count - 1; var j = bv.count - 1; var carry = 0; var output: [UInt8] = []
        while i >= 0 || j >= 0 || carry > 0 { let n = (i >= 0 ? Int(av[i]) - 48 : 0) + (j >= 0 ? Int(bv[j]) - 48 : 0) + carry; output.append(UInt8(n % 10 + 48)); carry = n / 10; i -= 1; j -= 1 }; return String(decoding: output.reversed(),as: UTF8.self)
    }
    private static func subtractUnsigned(_ a: String,_ b: String) -> String {
        let av = Array(a.utf8); let bv = Array(b.utf8); var i = av.count - 1; var j = bv.count - 1; var borrow = 0; var output: [UInt8] = []
        while i >= 0 { var n = Int(av[i]) - 48 - borrow - (j >= 0 ? Int(bv[j]) - 48 : 0); borrow = n < 0 ? 1 : 0; if n < 0 { n += 10 }; output.append(UInt8(n + 48)); i -= 1; j -= 1 }; return canonical(String(decoding: output.reversed(),as: UTF8.self))
    }
    private static func negative(_ value: String) -> String { value == "0" ? "0" : value.hasPrefix("-") ? String(value.dropFirst()) : "-" + value }
    private static func add(_ a: String,_ b: String) -> String {
        let an = a.hasPrefix("-"); let bn = b.hasPrefix("-"); let av = an ? String(a.dropFirst()) : a; let bv = bn ? String(b.dropFirst()) : b
        if an == bn { let result = addUnsigned(av,bv); return an && result != "0" ? "-" + result : result }; let compared = compareUnsigned(av,bv); if compared == 0 { return "0" }; let result = compared > 0 ? subtractUnsigned(av,bv) : subtractUnsigned(bv,av); return (compared > 0 ? an : bn) ? "-" + result : result
    }
    private static func t(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private static func compare(_ a: String,_ b: String) -> Int { let delta = add(a,negative(b)); return delta == "0" ? 0 : delta.hasPrefix("-") ? -1 : 1 }
    private static func maximum(_ a: String,_ b: String) -> String { compare(a,b) >= 0 ? a : b }
    private static func minimum(_ a: String,_ b: String) -> String { compare(a,b) <= 0 ? a : b }
    private static func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(values)? = v[k] else { return [] }; return values.compactMap { if case let .object(r) = $0 { return r }; return nil } }
    private static func sum(_ tx: Record,_ account: String) throws -> String { var value = "0"; for e in rows(tx,"entries") where t(e,"accountId") == account { _ = try AccountLedgerContract.minor(t(e,"amountMinor")); value = add(value,t(e,"amountMinor")) }; return value }
    private static func positive(_ tx: Record) throws -> String { var value = "0"; for e in rows(tx,"entries") { _ = try AccountLedgerContract.minor(t(e,"amountMinor")); value = add(value,maximum("0",t(e,"amountMinor"))) }; return value }
    private struct Allocation { let occurrence: Record; let plan: Record?; let link: Record; let tx: Record?; let amount: String; let eligible: String; let total: String; let fromCap: String; let toCap: String }
    static func preview(_ s: Snapshot,plan: Record,date: String) throws -> Record {
        try AccountLedgerContract.validate(collection: "finance_books",value: s.book); try AccountLedgerSchedule.validate(collection: "finance_plans",value: plan); let book = t(s.book,"id"); guard t(plan,"bookId") == book else { throw AccountLedgerError.invalid("计划不属于当前账本。") }; let key = try AccountLedgerScheduleOccurrence.key(book: book,schedule: t(plan,"id"),date: date); let id = "occurrence_" + String(key.prefix(24))
        let accounts = s.accounts.filter { t($0,"bookId") == book }; let transactions = s.transactions.filter { t($0,"bookId") == book }; let batches = s.batches.filter { t($0,"bookId") == book }; let sources = s.sources.filter { t($0,"bookId") == book }; let actual = s.conflicts.filter { $0["dependencyOnly"] != .bool(true) && $0["admissionOnly"] != .bool(true) }
        func dispute(_ c: String,_ id: String) -> Bool { actual.contains { t($0,"collection") == c && t($0,"id") == id } }
        let imported = try AccountLedgerCSVBatch.evaluate(book: book,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: actual); let withdrawal = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: book,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: actual); var facts = actual
        for i in imported.pendingTransactions.union(withdrawal.pendingTransactions) { facts.append(["collection": .string("finance_transactions"),"id": .string(i),"dependencyOnly": .bool(true)]) }
        for i in withdrawal.inactiveTransactions { facts.append(["collection": .string("finance_transactions"),"id": .string(i),"dependencyOnly": .bool(true),"inactiveOnly": .bool(true)]) }
        for tx in transactions where withdrawal.admittedTransactions.contains(t(tx,"id")) { facts.append(["collection": .string("finance_transactions"),"id": .string(t(tx,"id")),"admissionOnly": .bool(true),"admissionRevisionId": .string(t(tx,"revisionId"))]) }
        let pending = try AccountLedgerProjection.pending(book: book,accounts: accounts,transactions: transactions,conflicts: facts); let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (t($0,"id"),$0) }); let plans = s.plans.filter { t($0,"bookId") == book }; let scheduleMap = Dictionary(uniqueKeysWithValues: plans.filter { AccountLedgerSchedule.isSchedule(collection: "finance_plans",value: $0) }.map { (t($0,"id"),$0) }); let occurrences = plans.filter { AccountLedgerScheduleOccurrence.isOccurrence(collection: "finance_plans",value: $0) }; for o in occurrences { try AccountLedgerScheduleOccurrence.validate(collection: "finance_plans",value: o) }; let selected = occurrences.first { t($0,"id") == id }; var blocks = Set<String>()
        if dispute("finance_books",book) { blocks.insert("book_conflict") }; if dispute("finance_plans",t(plan,"id")) { blocks.insert("schedule_conflict") }; if t(plan,"currency") != t(s.book,"currency") { blocks.insert("currency_mismatch") }; if try !AccountLedgerScheduleOccurrence.isDue(plan,date: date) { blocks.insert("date_no_longer_scheduled") }
        if actual.contains(where: { c in t(c,"collection") == "finance_plans" && (t(c,"id").hasPrefix("occurrence_") || occurrences.contains { t($0,"id") == t(c,"id") }) }) { blocks.insert("occurrence_conflict") }
        var reasons: [String: Set<String>] = [:]; var allocations: [Allocation] = []
        for o in occurrences where t(o,"state") == "matched" {
            let oid = t(o,"id"); var why = Set<String>(); let p = scheduleMap[t(o,"scheduleId")]
            if let p { try AccountLedgerSchedule.validate(collection: "finance_plans",value: p); if t(o,"planRevisionId") != t(p,"revisionId") { why.insert("schedule_changed") }; if try !AccountLedgerScheduleOccurrence.isDue(p,date: t(o,"dueDate")) { why.insert("date_no_longer_scheduled") }; if dispute("finance_plans",t(p,"id")) { why.insert("schedule_conflict") }; if t(p,"currency") != t(s.book,"currency") { why.insert("currency_mismatch") } } else { why.insert("schedule_missing") }; if dispute("finance_plans",oid) { why.insert("occurrence_conflict") }
            for link in rows(o,"links") {
                let tx = txMap[t(link,"transactionId")]; var eligible = "0"; var total = "0"; var fromCap = "0"; var toCap = "0"
                if let tx {
                    if pending.contains(t(tx,"id")) { why.insert("transaction_pending") } else if tx["voided"] == .bool(true) || withdrawal.compensatedTransactions.contains(t(tx,"id")) || withdrawal.inactiveTransactions.contains(t(tx,"id")) { why.insert("transaction_inactive") } else {
                        if t(tx,"revisionId") != t(link,"transactionRevisionId") { why.insert("transaction_changed") }
                        if let p { let expected = t(p,"scheduleType") == "subscription" ? "expense" : "repayment"; let from = t(p,"fromAccountId"); let to = t(p,"toAccountId"); let funds = accounts.first { t($0,"id") == from }; let target = accounts.first { t($0,"id") == to }
                            if t(tx,"kind") != expected || funds == nil || target == nil || !["asset","liability"].contains(t(funds,"accountType")) || t(target,"accountType") != (expected == "expense" ? "expense" : "liability") || expected == "repayment" && t(funds,"accountType") != "asset" || from == book + "_receivable" { why.insert("transaction_accounts_mismatch") } else {
                                let refunds = transactions.filter { t($0,"kind") == "refund" && t($0,"originalTransactionId") == t(tx,"id") && $0["voided"] != .bool(true) && !pending.contains(t($0,"id")) }; var netTarget = try sum(tx,to); total = try positive(tx)
                                for r in refunds { netTarget = add(netTarget,try sum(r,to)); total = add(total,negative(try positive(r))) }; fromCap = maximum("0",negative(try sum(tx,from))); toCap = maximum("0",netTarget); eligible = minimum(fromCap,toCap); if compare(t(link,"amountMinor"),eligible) > 0 { why.insert("allocation_exceeds_current_net") }
                            }
                        }
                    }
                } else { why.insert("transaction_missing") }
                allocations.append(Allocation(occurrence: o,plan: p,link: link,tx: tx,amount: t(link,"amountMinor"),eligible: eligible,total: total,fromCap: fromCap,toCap: toCap))
            }
            reasons[oid] = why
        }
        let grouped = Dictionary(grouping: allocations,by: { t($0.link,"transactionId") })
        for all in grouped.values {
            let total = all.reduce("0") { add($0,$1.amount) }; let cap = all.map(\.total).reduce(all.first?.total ?? "0",minimum); var over = compare(total,cap) > 0
            for axis in ["fromAccountId","toAccountId"] { for same in Dictionary(grouping: all,by: { t($0.plan,axis) }).values { let total = same.reduce("0") { add($0,$1.amount) }; let caps = same.map { axis == "fromAccountId" ? $0.fromCap : $0.toCap }; let cap = caps.reduce(caps.first ?? "0",minimum); if compare(total,cap) > 0 { over = true } } }
            if over { for row in all { reasons[t(row.occurrence,"id"),default: []].insert("source_overallocated") } }
        }
        let byOccurrence = Dictionary(grouping: allocations,by: { t($0.occurrence,"id") }); var queue = reasons.filter { !$0.value.isEmpty }.map(\.key); var visited = Set<String>(); var index = 0
        while index < queue.count { let current = queue[index]; index += 1; if visited.insert(current).inserted { for row in byOccurrence[current] ?? [] { for next in grouped[t(row.link,"transactionId")] ?? [] { let neighbor = t(next.occurrence,"id"); if !visited.contains(neighbor) { reasons[neighbor,default: []].insert("source_allocation_needs_review"); queue.append(neighbor) } } } } }
        if let selected, t(selected,"planRevisionId") != t(plan,"revisionId") { blocks.insert("schedule_changed") }; blocks.formUnion(reasons[id] ?? []); let available = blocks.isEmpty; let selectedLinks = allocations.filter { t($0.occurrence,"id") == id }; let amount = selectedLinks.reduce("0") { add($0,$1.amount) }
        let output: [Record] = selectedLinks.map { row in ["transactionId": .string(t(row.link,"transactionId")),"transactionRevisionId": .string(t(row.link,"transactionRevisionId")),"amountMinor": .string(row.amount),"eligibleNetMinor": available ? .string(row.eligible) : .null,"transaction": row.tx.map(ConnorJSONValue.object) ?? .null] }
        return ["state": .string("schedule_occurrence_view"),"bookId": .string(book),"scheduleId": .string(t(plan,"id")),"dueDate": .string(date),"occurrenceId": .string(id),"plan": .object(plan),"occurrence": selected.map(ConnorJSONValue.object) ?? .null,"decisionState": .string(selected == nil ? "pending" : t(selected,"state")),"calculationAvailable": .bool(available),"needsReview": .bool(!available),"associatedMinor": available ? .string(amount) : .null,"expectedMinor": .string(t(plan,"expectedMinor")),"expectedAmountCovered": .bool(available && selected != nil && t(selected,"state") == "matched" && compare(amount,t(plan,"expectedMinor")) >= 0),"sourceCoverage": .string("matched_recorded_transactions"),"rows": .array(output.map(ConnorJSONValue.object)),"blockingReasons": .array(blocks.sorted().map(ConnorJSONValue.string)),"postedTransactionCount": .number(0)]
    }
}
