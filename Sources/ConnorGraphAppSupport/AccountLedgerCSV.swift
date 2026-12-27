import Foundation

public struct AccountLedgerCSVRow: Sendable {
    public let startLine: Int
    public let cells: [String]
    public let error: String?
}
public struct AccountLedgerCSVDocument: Sendable {
    public let headers: [String]
    public let rows: [AccountLedgerCSVRow]
}
/// Parses text only. Rows do not become postings, and cell contents remain literal data.
public enum AccountLedgerCSV {
    public static func parse(data: Data, delimiter: UInt8 = 44) throws -> AccountLedgerCSVDocument {
        try parse(decodeUTF8(data),delimiter: delimiter)
    }
    public static func decodeUTF8(_ data: Data) throws -> String {
        guard data.count <= 20 * 1024 * 1024 else { throw AccountLedgerError.invalid("文本超过 20 MiB，请分批导入。") }
        guard String(data: data,encoding: .utf8) != nil else { throw AccountLedgerError.invalid("文件不是有效 UTF-8 文本。") }
        // Decode validated bytes literally, retaining the BOM and original line endings.
        return String(decoding: data,as: UTF8.self)
    }
    public static func parse(_ input: String, delimiter: UInt8 = 44) throws -> AccountLedgerCSVDocument {
        guard [44,59,9].contains(delimiter) else { throw AccountLedgerError.invalid("请选择逗号、分号或制表符分隔。") }
        guard input.utf8.count <= 20 * 1024 * 1024 else { throw AccountLedgerError.invalid("文本超过 20 MiB，请分批导入。") }
        let bytes = Array(input.utf8)
        var records: [(Int,[String])] = []; var cells: [String] = []; var cell: [UInt8] = []
        var quoted = false; var closed = false; var started = false; var line = 1; var startLine = 1
        func finishCell() throws {
            guard cell.count <= 64 * 1024 else { throw AccountLedgerError.invalid("第 \(startLine) 行单元格超过 64 KiB。") }
            cells.append(String(decoding: cell,as: UTF8.self)); cell.removeAll(keepingCapacity: true); closed = false
            guard cells.count <= 256 else { throw AccountLedgerError.invalid("第 \(startLine) 行超过 256 列。") }
        }
        func finishRecord() throws {
            try finishCell(); records.append((startLine,cells)); cells.removeAll(keepingCapacity: true); started = false
            guard records.count <= 100001 else { throw AccountLedgerError.invalid("数据记录超过 100000 条，请分批导入。") }
        }
        var i = bytes.starts(with: [239,187,191]) ? 3 : 0
        while i < bytes.count {
            let c = bytes[i]; guard c != 0 else { throw AccountLedgerError.invalid("第 \(line) 行含无效空字符。") }
            if quoted {
                if c == 34 { if i + 1 < bytes.count && bytes[i+1] == 34 { cell.append(34); i += 1 } else { quoted = false; closed = true } }
                else { cell.append(c); if c == 13 { if i + 1 < bytes.count && bytes[i+1] == 10 { cell.append(10); i += 1 }; line += 1 } else if c == 10 { line += 1 } }
            } else {
                guard !closed || c == delimiter || c == 13 || c == 10 else { throw AccountLedgerError.invalid("第 \(line) 行引号后存在多余内容。") }
                if c == 34 { guard cell.isEmpty else { throw AccountLedgerError.invalid("第 \(line) 行字段中的引号须转义。") }; quoted = true; started = true }
                else if c == delimiter { try finishCell(); started = true }
                else if c == 13 || c == 10 { try finishRecord(); if c == 13 && i + 1 < bytes.count && bytes[i+1] == 10 { i += 1 }; line += 1; startLine = line }
                else { cell.append(c); started = true }
            }
            i += 1
        }
        guard !quoted else { throw AccountLedgerError.invalid("第 \(startLine) 行的引号未闭合。") }
        if started || closed || !cells.isEmpty || !cell.isEmpty { try finishRecord() }
        guard let first = records.first else { throw AccountLedgerError.invalid("没有找到表头。") }
        let headers = first.1.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }
        guard !headers.contains(where: { $0.isEmpty }), Set(headers.map { Data($0.utf8) }).count == headers.count else { throw AccountLedgerError.invalid("表头名称不能为空或重复。") }
        let rows = records.dropFirst().map { AccountLedgerCSVRow(startLine: $0.0,cells: $0.1,error: $0.1.count == headers.count ? nil : "该行有 \($0.1.count) 列，表头有 \(headers.count) 列。") }
        return AccountLedgerCSVDocument(headers: headers,rows: rows)
    }
}
