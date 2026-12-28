import Foundation

/// Calendar-only expansion; no postings or notification delivery.
enum AccountLedgerRecurrence {
    private static func date(_ s: String) throws -> (Int,Int,Int) { guard AccountLedgerCSVMapping.validDate(s) else { throw AccountLedgerError.invalid("周期日期无效。") }; let parts = s.split(separator: "-").compactMap { Int($0) }; return (parts[0],parts[1],parts[2]) }
    private static func month(_ d: (Int,Int,Int)) -> Int { (d.0 - 1) * 12 + d.1 - 1 }
    private static func due(_ m: Int,_ anchor: Int) -> String { let y = m / 12 + 1; let mo = m % 12 + 1; let days = [31,y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) ? 29 : 28,31,30,31,30,31,31,30,31,30,31]; return String(format: "%04d-%02d-%02d",y,mo,min(anchor,days[mo - 1])) }
    static func preview(startDate: String,anchorDay: Int,intervalMonths: Int,from: String,toExclusive: String,offset: Int = 0,limit: Int = 100) throws -> [String: ConnorJSONValue] {
        let start = try date(startDate); let first = try date(from); let end = toExclusive == "10000-01-01" ? nil : try date(toExclusive)
        guard (1...31).contains(anchorDay), (1...120).contains(intervalMonths), (0...120000).contains(offset), (1...200).contains(limit), startDate == due(month(start),anchorDay), end == nil || from < toExclusive else { throw AccountLedgerError.invalid("周期锚点、期间或分页无效。") }
        let base = month(start); var firstN = max(0,(month(first) - base + intervalMonths - 1) / intervalMonths); let lastMonth = end.map(month) ?? 119987; var lastN = lastMonth < base ? -1 : (lastMonth - base) / intervalMonths
        if base + firstN * intervalMonths <= 119987 && due(base + firstN * intervalMonths,anchorDay) < from { firstN += 1 }
        if lastN >= 0 && end != nil && due(base + lastN * intervalMonths,anchorDay) >= toExclusive { lastN -= 1 }
        let total = max(0,lastN - firstN + 1); var rows: [ConnorJSONValue] = []
        if offset < total { for index in offset..<min(total,offset + limit) { let ordinal = firstN + index; rows.append(.object(["ordinal": .number(Double(ordinal)),"businessDate": .string(due(base + ordinal * intervalMonths,anchorDay))])) } }
        return ["state": .string("recurrence_preview"),"startDate": .string(startDate),"anchorDay": .number(Double(anchorDay)),"intervalMonths": .number(Double(intervalMonths)),"from": .string(from),"toExclusive": .string(toExclusive),"totalCount": .number(Double(total)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < total),"rows": .array(rows),"postedTransactionCount": .number(0)]
    }
}
