import Foundation
import CryptoKit

/// Recorded facts and cycle consumption. A result never authorizes an OS notification.
enum AccountLedgerBudgetAlertProjection {
    typealias Record = [String: ConnorJSONValue]
    private static func t(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private static func flag(_ v: Record,_ k: String) -> Bool { v[k] == .bool(true) }
    private static func actual(_ v: Record) -> Bool { !flag(v,"dependencyOnly") && !flag(v,"admissionOnly") }
    private static func frame(_ xs: [String]) -> String { xs.map { String($0.utf8.count) + ":" + $0 }.joined() }
    private static func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(xs)? = v[k] else { return [] }; return xs.compactMap { if case let .object(v) = $0 { return v }; return nil } }
    private static func array(_ xs: [Int]) -> ConnorJSONValue { .array(xs.map { .number(Double($0)) }) }
    static func observe(_ s: AccountLedgerBudgetCarryProjection.Snapshot,budget: String,localDevice: String,history: [Record]) throws -> Record {
        let view = try AccountLedgerBudgetCarryProjection.overview(s,target: budget,offset: 0,limit: 1)
        let plan: Record? = { if case let .object(v)? = view["budget"] { return v }; return nil }()
        let book = t(s.book,"id"),configID = "alertcfg_" + String(try AccountLedgerBudgetAlert.key(book: book,budget: budget).prefix(24))
        let configs = s.plans.filter { t($0,"id") == configID }; guard configs.count <= 1 else { throw AccountLedgerError.invalid("阈值设置身份重复。") }; let config = configs.first
        var blocks = Set<String>(); if flag(s.book,"archived") { blocks.insert("book_archived") }
        if let plan { if flag(plan,"archived") { blocks.insert("budget_archived") }; if s.today < t(plan,"fromDate") || t(plan,"toExclusive") != "10000-01-01" && s.today >= t(plan,"toExclusive") { blocks.insert("outside_budget_period") } } else { blocks.insert("budget_missing") }
        if let config { try AccountLedgerBudgetAlert.validate(collection: "finance_plans",value: config); guard AccountLedgerBudgetAlert.isAlert(collection: "finance_plans",value: config) && t(config,"bookId") == book && t(config,"budgetId") == budget else { throw AccountLedgerError.invalid("阈值设置身份不一致。") }; if !flag(config,"enabled") { blocks.insert("alert_disabled") }; if localDevice.isEmpty { blocks.insert("device_unavailable") } else if t(config,"deviceId") != localDevice { blocks.insert("foreign_device") } } else { blocks.insert("alert_config_missing") }
        if s.conflicts.contains(where: { actual($0) && t($0,"collection") == "finance_plans" && t($0,"id") == configID }) { blocks.insert("alert_config_conflict") }
        if !flag(view,"calculationAvailable") { blocks.insert("budget_actual_unavailable") }; if !flag(view,"recordedAmountsComplete") { blocks.insert("budget_amounts_incomplete") }; if case let .array(reasons)? = view["blockingReasons"] { for case let .string(reason) in reasons { blocks.insert(reason) } }
        var consumed = Set<Int>()
        if let plan { for row in history + s.plans + s.conflicts.compactMap({ if case let .object(v)? = $0["remote"] { return v }; return nil }) { if !AccountLedgerBudgetAlertNotice.isNotice(collection: "finance_plans",value: row) || t(row,"bookId") != book || t(row,"budgetId") != budget || t(row,"fromDate") != t(plan,"fromDate") || t(row,"toExclusive") != t(plan,"toExclusive") { continue }; try AccountLedgerBudgetAlertNotice.validate(collection: "finance_plans",value: row); if case let .number(n)? = row["thresholdLevel"],let level = Int(exactly: n) { consumed.insert(level) } } }
        var reached: [Int] = []
        if flag(view,"calculationAvailable") && flag(view,"recordedAmountsComplete"),let config {
            let used = t(view,"usedMinor"),limit = t(view,"effectiveLimitMinor")
            if used != "0" && !used.hasPrefix("-") {
                if limit == "0" { reached = [0] } else if !limit.hasPrefix("-"),case let .array(points)? = config["thresholdBasisPoints"] {
                    // Exact decimal long division, with no binary floating point for money.
                    let usage = AccountLedgerBudget.usage(used,limit)
                    for case let .number(n) in points { guard let level = Int(exactly: n) else { throw AccountLedgerError.invalid("阈值无效。") }; let rhs = String(level); if usage.utf8.count > rhs.utf8.count || usage.utf8.count == rhs.utf8.count && usage >= rhs { reached.append(level) } }
                }
            }
        }
        let candidate = blocks.isEmpty ? reached.filter { level in !consumed.contains(0) && !consumed.contains(where: { $0 >= level }) }.max() : nil
        var stamps = [frame(["finance_books",book,t(s.book,"revisionId")])]
        let plans = s.plans.filter { AccountLedgerBudget.isBudget(collection: "finance_plans",value: $0) || AccountLedgerBudgetCarry.isCarry(collection: "finance_plans",value: $0) || t($0,"id") == configID }
        for (collection,values) in [("finance_accounts",s.accounts),("finance_transactions",s.transactions),("finance_plans",plans),("finance_batches",s.batches),("finance_sources",s.sources)] { stamps += values.map { frame([collection,t($0,"id"),t($0,"revisionId")]) } }
        for c in s.conflicts.filter(actual) { let remote: Record? = { if case let .object(v)? = c["remote"] { return v }; return nil }(); if t(c,"collection") == "finance_plans" && t(c,"id") != budget && t(c,"id") != configID && !AccountLedgerBudget.isBudget(collection: "finance_plans",value: remote) && !AccountLedgerBudgetCarry.isCarry(collection: "finance_plans",value: remote) { continue }; guard case let .number(n)? = c["version"],let version = Int64(exactly: n) else { throw AccountLedgerError.invalid("冲突版本无效。") }; stamps.append(frame(["conflict",t(c,"collection"),t(c,"id"),String(version),flag(c,"deleted") ? "deleted" : "live",t(remote,"id"),t(remote,"revisionId")])) }
        let basis = SHA256.hash(data: Data(frame(["budget-alert-observation-v1",s.context,book,s.today,budget,localDevice] + stamps.sorted()).utf8)).map { String(format: "%02x",$0) }.joined()
        return ["state": .string("budget_alert_observation"),"bookId": .string(book),"budgetId": .string(budget),"config": config.map(ConnorJSONValue.object) ?? .null,"budget": plan.map(ConnorJSONValue.object) ?? .null,"actual": .object(view),"basis": .string(basis),"today": .string(s.today),"financiallyEligible": .bool(blocks.isEmpty && !reached.isEmpty),"candidateLevel": candidate.map { .number(Double($0)) } ?? .null,"reachedLevels": array(reached),"consumedLevels": array(consumed.sorted()),"requiresConfirmedClaim": .bool(true),"blockingReasons": .array(blocks.sorted().map(ConnorJSONValue.string)),"postedTransactionCount": .number(0)]
    }
}
