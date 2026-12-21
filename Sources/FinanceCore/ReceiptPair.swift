import Foundation

enum ReceiptPair {
    private static let base = ["日期","金额","方向"]
    private static let ids = ["开票方编号","凭证编号"]

    static func table(_ bytes:Data) throws -> String {
        let rows = try bytes.starts(with:[80,75,3,4]) ? WalletWorkbook.read(bytes,receipt:true) : StatementCSV.rows(bytes)
        guard rows.count == 2, rows[0].count == rows[1].count, Set(rows[0]).count == rows[0].count,
              Set(rows[0]).isSuperset(of:base), Set(rows[0]).isSubset(of:base+ids),
              rows[1].allSatisfy({ !$0.isEmpty && !$0.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
              }) }) else { throw FinanceError.invalid }
        let text = zip(rows[0],rows[1]).map { $0 + "：" + $1 }.joined(separator:"\n")
        guard read(text) != nil else { throw FinanceError.invalid }
        return text
    }

    private static func read(_ text: String) -> [String:String]? {
        guard text.utf8.count <= 65536, !text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .format ||
            ($0.properties.generalCategory == .control && ![9,10,13].contains($0.value))
        }) else { return nil }
        let parsed = ReceiptFields(text)
        guard !parsed.truncated, parsed.fields.count == 3 else { return nil }
        var values = [String:String]()
        var page = 0, pages = Set<Int>()
        let spaces = CharacterSet(charactersIn: " \t")
        for raw in text.utf8.split(separator: 10) {
            let line = String(decoding: raw.last == 13 ? raw.dropLast() : raw, as: UTF8.self)
                .trimmingCharacters(in: spaces)
            if line.hasPrefix("第 "), line.hasSuffix(" 页") { page += 1 }
            guard let label = (base + ids).first(where: { line.hasPrefix($0) }) else { continue }
            pages.insert(page)
            let parts = line.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "：" }
            guard values[label] == nil, parts.count == 2,
                  parts[0].trimmingCharacters(in: spaces) == label else { return nil }
            let value = parts[1].trimmingCharacters(in: spaces)
            if ids.contains(label) {
                guard (1...64).contains(value.utf8.count), value.utf8.allSatisfy({
                    $0 == 45 || (48...57).contains($0) || (65...90).contains($0)
                }) else { return nil }
            }
            values[label] = value
        }
        guard pages.count == 1, base.allSatisfy({ values[$0] != nil }) else { return nil }
        return values
    }

    static func compare(_ first: String, _ second: String) -> String {
        guard let a = read(first), let b = read(second) else { return "字段缺失、有歧义或跨页，请逐件核对。" }
        let different = (base + ids).filter { a[$0] != nil && b[$0] != nil && a[$0] != b[$0] }
        if !different.isEmpty { return different.joined(separator:"、") + "不一致，请逐件核对。" }
        if ids.allSatisfy({ a[$0] != nil && b[$0] != nil }) {
            return "日期、金额、方向和两项编号相同，请核对是否同一凭证。"
        }
        return "同日同额同向，编号不全，无法判断是否同一凭证。"
    }
}

#if canImport(PDFKit) && canImport(Vision)
extension FinanceService {
    func compareOriginals(_ first: String, _ second: String) throws -> String {
        guard first != second else { throw FinanceError.invalid }
        let a = try previewOriginalText(first)
        let b = try previewOriginalText(second)
        let result = ReceiptPair.compare(a,b)
        try Task.checkCancellation()
        try session.authorized {}
        return result
    }
}
#endif
