import Foundation

/// New ordinary account-data schema, independent of retired finance storage.
public enum AccountLedgerError: Error, LocalizedError, Sendable {
    case invalid(String)
    public var errorDescription: String? { if case let .invalid(message) = self { return message }; return nil }
}

public enum AccountLedgerContract {
    public static let collections = ["finance_books", "finance_accounts", "finance_categories", "finance_transactions", "finance_sources", "finance_batches", "finance_attachments", "finance_plans", "finance_claims", "finance_investments", "finance_reports"]
    public static func text(_ value: [String: ConnorJSONValue], _ key: String) -> String {
        if case let .string(result)? = value[key] { return result }; return ""
    }
    public static func minor(_ value: String) throws -> Decimal {
        guard value.utf8.count <= 20, value.range(of: #"\A(0|-?[1-9][0-9]*)\z"#, options: .regularExpression) != nil,
              let n = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")),
              abs(n) <= Decimal(string: "9223372036854775807")! else { throw AccountLedgerError.invalid("金额格式或范围无效。") }
        return n
    }
    public static func parseAmount(_ value: String, currency: String) throws -> String {
        let precision = currency == "JPY" ? 0 : 2
        let pattern = precision == 0 ? #"\A[1-9][0-9]*\z"# : #"\A(0|[1-9][0-9]*)(\.[0-9]{1,2})?\z"#
        guard value.range(of: pattern, options: .regularExpression) != nil else { throw AccountLedgerError.invalid("金额精度或格式无效。") }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let fraction = parts.count > 1 ? parts[1] : ""
        let raw = parts[0] + (precision == 0 ? "" : fraction.padding(toLength: 2, withPad: "0", startingAt: 0))
        let canonical = String(raw.drop(while: { $0 == "0" }))
        let result = try minor(canonical.isEmpty ? "0" : canonical)
        guard result > 0 else { throw AccountLedgerError.invalid("金额须大于零。") }
        return NSDecimalNumber(decimal: result).stringValue
    }
    public static func newRecord(id: String, bookID: String) -> [String: ConnorJSONValue] {
        ["schemaVersion": .number(2), "id": .string(id), "bookId": .string(bookID), "revisionId": .string(UUID().uuidString.lowercased())]
    }
    public static func parseBalance(_ value: String, currency: String) throws -> String {
        let negative = value.hasPrefix("-"); let absolute = negative ? String(value.dropFirst()) : value
        if absolute == "0" || currency != "JPY" && ["0.0","0.00"].contains(absolute) { return "0" }
        let n = try parseAmount(absolute,currency: currency); return negative ? "-" + n : n
    }
    public static func validate(collection: String, value: [String: ConnorJSONValue]) throws {
        for key in ["openingKnown","archived","voided"] { if let flag = value[key] { guard case .bool = flag else { throw AccountLedgerError.invalid("账务状态字段须为JSON布尔值。") } } }
        func validID(_ id: String) -> Bool { id.range(of: #"\A[a-zA-Z0-9_-]{1,128}\z"#, options: .regularExpression) != nil }
        guard collections.contains(collection), value["schemaVersion"] == .number(2),
              ["id", "bookId", "revisionId"].allSatisfy({ validID(text(value, $0)) }) else { throw AccountLedgerError.invalid("账务版本或标识无效。") }
        if let parent = value["parentRevisionId"] { switch parent { case .null, .string(_): break; default: throw AccountLedgerError.invalid("父版本须为文本或null。") } }
        guard text(value,"revisionId") != text(value,"parentRevisionId") else { throw AccountLedgerError.invalid("修订不能引用自身。") }
        try AccountLedgerCSVReview.validate(collection: collection,value: value)
        try AccountLedgerImportDraft.validate(collection: collection,value: value)
        if !text(value, "parentRevisionId").isEmpty && !validID(text(value, "parentRevisionId")) { throw AccountLedgerError.invalid("父版本无效。") }
        if collection == "finance_books" {
            guard text(value, "id") == text(value, "bookId"), !text(value, "name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text(value, "name").utf8.count <= 240, ["CNY", "USD", "HKD", "EUR", "JPY"].contains(text(value, "currency")),
                  TimeZone(identifier: text(value, "timeZone")) != nil else { throw AccountLedgerError.invalid("账本名称、币种或时区无效。") }
        }
        if collection == "finance_accounts" {
            guard !text(value, "name").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ["asset", "liability", "income", "expense", "equity"].contains(text(value, "accountType")) else { throw AccountLedgerError.invalid("账户名称或类型无效。") }
        }
        if collection == "finance_accounts" {
            try AccountLedgerAdjustment.validatePair(value,id: "adjustmentHeadId",revision: "adjustmentHeadRevisionId")
            guard text(value,"adjustmentHeadId").isEmpty || ["asset","liability"].contains(text(value,"accountType")) && text(value,"id") != text(value,"bookId") + "_receivable" else { throw AccountLedgerError.invalid("只有资金账户可以采用余额调整链。") }
            if !text(value,"openingDate").isEmpty, !AccountLedgerReconciliation.validDate(text(value,"openingDate")) { throw AccountLedgerError.invalid("账户开通日期无效。") }
            if let opening = value["openingMinor"], opening != .null { _ = try minor(text(value,"openingMinor")); guard value["openingKnown"] == .bool(true) else { throw AccountLedgerError.invalid("期初金额与未知状态矛盾。") } }
            let ref = text(value,"openingTransactionId")
            let needsOpening = try AccountLedgerBusinessRules.hasOpening(value)
            guard needsOpening ? validID(ref) : ref.isEmpty else { throw AccountLedgerError.invalid("账户期初来源无效。") }
        }
        if collection == "finance_reports", text(value,"kind") == "reconciliation" {
            guard validID(text(value,"accountId")), text(value,"basis").range(of: #"\A[0-9a-f]{64}\z"#,options: .regularExpression) != nil, ["matched","difference","opening_unknown","pending"].contains(text(value,"status")), AccountLedgerReconciliation.validDate(text(value,"businessDate")) else { throw AccountLedgerError.invalid("核对记录无效。") }
            _ = try minor(text(value,"observedMinor"))
        }
        try AccountLedgerBudgetAlertNotice.validate(collection: collection,value: value)
        try AccountLedgerBudgetAlert.validate(collection: collection,value: value)
        try AccountLedgerBudgetCarry.validate(collection: collection,value: value)
        try AccountLedgerBudget.validate(collection: collection,value: value)
        try AccountLedgerSchedule.validate(collection: collection,value: value)
        try AccountLedgerScheduleOccurrence.validate(collection: collection,value: value)
        try AccountLedgerScheduleReminder.validate(collection: collection,value: value)
        try AccountLedgerScheduleNotice.validate(collection: collection,value: value)
        try AccountLedgerSavingsGoal.validate(collection: collection,value: value)
        try AccountLedgerSavingsAllocation.validate(collection: collection,value: value)
        try AccountLedgerCSVBatch.validate(collection: collection,value: value)
        try AccountLedgerCSVWithdrawal.validate(collection: collection,value: value)
        try AccountLedgerExternalIdentity.validate(collection: collection,value: value)
        try AccountLedgerCSVIdentityPlan.validate(collection: collection,value: value)
        guard collection == "finance_transactions" else { return }
        let date = text(value, "businessDate")
        let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        guard date.count == 10, let parsed = formatter.date(from: date), formatter.string(from: parsed) == date else { throw AccountLedgerError.invalid("业务日期无效。") }
        guard ["expense", "income", "transfer", "refund", "repayment", "opening", "adjustment", "claim", "investment", "reversal"].contains(text(value, "kind")),
              case let .array(entries)? = value["entries"], (2...256).contains(entries.count) else { throw AccountLedgerError.invalid("交易类型或分录数量无效。") }
        var total = Decimal.zero
        for entry in entries {
            guard case let .object(fields) = entry, validID(text(fields, "accountId")) else { throw AccountLedgerError.invalid("分录账户无效。") }
            let amount = try minor(text(fields, "amountMinor"))
            guard amount != 0 else { throw AccountLedgerError.invalid("分录金额不能为零。") }
            total += amount
        }
        guard total == 0 else { throw AccountLedgerError.invalid("分录借贷不平衡。") }
        if text(value,"kind") == "adjustment" { try AccountLedgerAdjustment.validateShape(value) }
    }
}
