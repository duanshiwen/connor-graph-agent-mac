import Foundation

// Single-sheet, text timestamps only. No formulas, style/date inference,
// external relationships, or IEEE-754 conversion of monetary values.
final class WalletWorkbook: NSObject, XMLParserDelegate {
    private var strings = [String]()
    private var rows = [[String]]()
    private var depth = 0, nodes = 0, cellBytes = 0, sheetCount = 0
    private var row: Int?, column: Int?
    private var cellType = "", value = "", element: String?
    private var shared = false, inString = false

    private var receipt = false

    static func read(_ bytes: Data, receipt: Bool = false) throws -> [[String]] {
        let parts = try WorkbookZIP.parts(bytes)
        let worksheet = "xl/worksheets/sheet1.xml"
        guard let sheet = parts[worksheet], let workbook = parts["xl/workbook.xml"],
              parts.keys.filter({ $0.hasPrefix("xl/worksheets/") && $0.hasSuffix(".xml") }).count == 1,
              let content = parts["[Content_Types].xml"],
              let types = String(data: content, encoding: .utf8)?.lowercased(),
              !types.contains("macro"), !types.contains("vbaproject"),
              types.contains("spreadsheetml.sheet.main+xml") else { throw FinanceError.unsupported }
        let reader = WalletWorkbook()
        reader.receipt = receipt
        for (name, data) in parts where name.hasSuffix(".rels") || name == "[Content_Types].xml" {
            try reader.parse(data)
        }
        try reader.parse(workbook)
        guard reader.sheetCount == 1 else { throw FinanceError.unsupported }
        if let strings = parts["xl/sharedStrings.xml"] {
            reader.shared = true
            try reader.parse(strings)
            reader.shared = false
        }
        try reader.parse(sheet)
        guard !reader.rows.isEmpty, reader.sheetCount == 1 else { throw FinanceError.invalid }
        return reader.rows
    }

    private func parse(_ data: Data) throws {
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY") else { throw FinanceError.invalid }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse(), parser.parserError == nil, depth == 0, row == nil, column == nil,
              !inString, element == nil else { throw FinanceError.invalid }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String]) {
        depth += 1
        nodes += 1
        guard depth <= 64, nodes <= 500_000 else { parser.abortParsing(); return }
        if receipt {
            if name == "sheet", (attrs["state"] ?? "visible") != "visible" { parser.abortParsing(); return }
            if ["row","col"].contains(name), !["0","false"].contains(attrs["hidden"] ?? "0") { parser.abortParsing(); return }
            if name == "mergeCell" || (name == "sheetFormatPr" && !["0","false"].contains(attrs["zeroHeight"] ?? "0")) {
                parser.abortParsing(); return
            }
        }
        switch name {
        case "f", "formula", "formula1", "formula2", "externalReferences", "oleObjects", "hyperlink":
            parser.abortParsing()
        case "Relationship":
            if attrs["TargetMode"]?.lowercased() == "external" || attrs["Target"]?.contains(":") == true {
                parser.abortParsing()
            }
        case "sheet": sheetCount += 1
        case "si":
            guard shared, !inString else { parser.abortParsing(); return }
            inString = true
            value = ""
        case "row":
            guard !shared, row == nil, let text = attrs["r"], let n = Int(text), n > rows.count, n <= 100001,
                  String(n) == text else { parser.abortParsing(); return }
            if receipt && n > 2 { parser.abortParsing(); return }
            row = n
            rows.append(contentsOf: repeatElement([], count: n - rows.count))
        case "c":
            guard let row, column == nil, let address = attrs["r"] else { parser.abortParsing(); return }
            let letters = address.utf8.prefix { (65...90).contains($0) }
            guard (1...2).contains(letters.count), address.dropFirst(letters.count) == String(row)
            else { parser.abortParsing(); return }
            let col = letters.reduce(0) { $0 * 26 + Int($1) - 64 }
            guard col <= 128, col > rows[row - 1].count else { parser.abortParsing(); return }
            column = col
            cellType = attrs["t"] ?? "n"
            if receipt && !["s","inlineStr"].contains(cellType) { parser.abortParsing(); return }
            value = ""
            guard ["s", "inlineStr", "n", "str"].contains(cellType) else { parser.abortParsing(); return }
        case "v", "t":
            guard element == nil, inString || column != nil else { parser.abortParsing(); return }
            element = name
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard element != nil else { return }
        value += string
        if value.utf8.count > 65536 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        switch name {
        case "v", "t": element = nil
        case "si":
            strings.append(value)
            inString = false
        case "c":
            guard let row, let column else { parser.abortParsing(); return }
            if cellType == "s" {
                guard let index = Int(value), strings.indices.contains(index), String(index) == value
                else { parser.abortParsing(); return }
                value = strings[index]
            }
            cellBytes += value.utf8.count
            guard cellBytes <= 16 << 20, !StatementCSV.isFormula(value) else { parser.abortParsing(); return }
            let gaps = column - rows[row - 1].count - 1
            rows[row - 1].append(contentsOf: repeatElement("", count: gaps))
            rows[row - 1].append(value)
            self.column = nil
        case "row": row = nil
        default: break
        }
    }
}
