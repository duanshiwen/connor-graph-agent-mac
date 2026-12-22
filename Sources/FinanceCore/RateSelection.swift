import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum ReportRateInput {
    static let header = "date,from,to,rate,source"
    static func parse(_ text: String, base: Currency, display: Currency, prior: Bool,
                      requireHeader: Bool = false) throws -> [ExchangeQuote] {
        if text.isEmpty && !requireHeader { return [] }
        guard text.utf8.count <= 131072, display != base else { throw FinanceError.invalid }
        var rows = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if rows.first == header { rows.removeFirst() }
        else if requireHeader { throw FinanceError.invalid }
        while rows.last == "" { rows.removeLast() }
        guard (1...366).contains(rows.count) else { throw FinanceError.invalid }
        var dates = Set<String>()
        return try rows.map { line in
            let fields = line.components(separatedBy: ",")
            guard fields.count == 5, fields[1] == base.rawValue, fields[2] == display.rawValue,
                  validDate(fields[0]), dates.insert(fields[0]).inserted,
                  let first = fields[4].first, !"=+-@".contains(first), fields[4].utf8.count <= 160,
                  fields[4] == fields[4].trimmingCharacters(in: .whitespacesAndNewlines),
                  !line.contains("\""), line.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw FinanceError.invalid }
            let quote = ExchangeQuote(from: base, to: display, date: fields[0], rate: fields[3],
                                      source: fields[4], confirmedPrior: prior)
            _ = try quote.convert(0, through: quote.date)
            return quote
        }.sorted { $0.date < $1.date }
    }

    static func load(_ url: URL) throws -> String {
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              (1...131072).contains(size) else { throw FinanceError.invalid }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: size+1), data.count == size,
              var text = String(data: data, encoding: .utf8) else { throw FinanceError.invalid }
        if text.first == "\u{feff}" { text.removeFirst() }
        return text
    }
}

struct RateSelection: View {
    let model: FinanceViewModel
    let base: Currency
    let month: String
    var previous:MonthReport?=nil
    @State private var unit: Currency?
    @State private var input = ""
    @State private var note = ""
    @State private var prior = false
    @State private var picking = false
    private var display: Currency { unit ?? base }

    var body: some View {
        Picker("报告币种", selection: Binding(get: { display }, set: { unit = $0; input = ""; prior = false })) {
            ForEach(Currency.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
        }
        if display != base {
            Text("每行填写日期、原币、报告币、汇率、来源，用英文逗号分隔。")
            TextField("2024-02-29,USD,CNY,7.20,手录", text: $input, axis: .vertical)
                .lineLimit(2...6).privacySensitive().onChange(of: input) { _,_ in prior = false }
            Button("选择汇率 CSV") { picking = true }.frame(minHeight: 48)
            Toggle("缺当日值时沿用此前最近一条汇率", isOn: $prior)
        }
        if !note.isEmpty { Text(note) }
        Button("生成预览") {
            do {
                let quotes = try ReportRateInput.parse(input, base: base, display: display, prior: prior)
                let inputs:MonthReport.Inputs
                if let previous {
                    guard let journal=model.journal else { throw FinanceError.stale }
                    inputs=try previous.repriced(in:journal,display:display,rates:quotes)
                } else {
                    inputs=MonthReport.Inputs(month:month,display:display,dailyRates:quotes)
                }
                note = ""
                Task { await model.prepareReport(inputs) }
            } catch { note = "请核对币对、日期、汇率和来源。" }
        }.frame(minHeight: 48)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.commaSeparatedText]) { result in
            guard !model.hidden, let url = try? result.get() else { return }
            do {
                let text = try ReportRateInput.load(url)
                _ = try ReportRateInput.parse(text, base: base, display: display, prior: false, requireHeader: true)
                prior = false
                input = text
                note = "已载入草稿。请核对后生成预览。"
            } catch { note = "请使用 UTF-8 文件，表头为 " + ReportRateInput.header }
        }
        .onChange(of: month) { _,_ in prior = false }
        .onDisappear { prior = false; input = ""; note = "" }
    }
}
