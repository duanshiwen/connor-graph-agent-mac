import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

// Only the native picker callbacks in this file can construct a filesystem destination.
struct CSVSaveTarget: Sendable {
    private let publish: @Sendable (Data) throws -> Void
    fileprivate init(publish: @escaping @Sendable (Data) throws -> Void) { self.publish = publish }
    func write(_ data: Data) throws { try publish(data) }

    #if FINANCE_ISOLATED_TESTS
    static func memory(_ receive: @escaping @Sendable (Data) throws -> Void) -> Self { Self(publish: receive) }
    #endif

    #if os(macOS)
    @MainActor fileprivate static func choose() async -> Self? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "账务报表.csv"
        guard await panel.begin() == .OK, let url = panel.url, url.isFileURL else { return nil }
        return Self { data in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            try data.write(to: url, options: .atomic)
        }
    }
    #else
    fileprivate static func pickedFolder(_ folder: URL) -> Self {
        Self { data in
            guard folder.isFileURL, folder.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
            defer { folder.stopAccessingSecurityScopedResource() }
            let info = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { throw FinanceError.denied }
            // A user-selected folder avoids staging plaintext in the app's document exporter cache.
            let url = folder.appendingPathComponent("账务报表-" + financeID() + ".csv")
            try data.write(to: url, options: .atomic)
        }
    }
    #endif
}

struct CSVExportView: View {
    let service: FinanceService
    let journal: Journal
    @State private var options = JournalCSV()
    @State private var ticket: JournalCSV.Ticket?
    @State private var message = ""
    @State private var picking = false
    @State private var busy = false
    @State private var generation = UUID()

    var body: some View {
        Section("导出本机账务 CSV") {
            if !message.isEmpty { Text(message) }
            if let ticket {
                let selected = ticket.options
                Text("开始日 " + selected.from + " · 截止日（不含） " + selected.until)
                Text("\(ticket.rows) 行 · " + selected.columns.map(\.rawValue).joined(separator: ", "))
                Text(selected.mode == .masked ? "日期保留到月，交易 ID 和科目替换为 ***。金额和币种仍是明文。" :
                       "完整明文，包含所选的日期、标识、科目和金额。")
                if selected.columns.contains(where:{ [.merchant,.note,.paymentChannel].contains($0) }) {
                    Text(selected.mode == .masked ? "所选商户、备注和支付渠道替换为 ***。" : "所选商户、备注和支付渠道将逐行明文导出。")
                }
                Text("CSV 不能用于恢复账本。保存后，其他有文件权限的应用可能读取内容。")
                if service.session.csvExportEnabled {
                    #if os(macOS)
                    Button("确认导出并选择保存位置") {
                        busy = true
                        Task {
                            if let target = await CSVSaveTarget.choose() { await export(ticket, to: target) }
                            else { cancel() }
                        }
                    }.frame(minHeight: 48)
                    #else
                    Button("确认导出并选择保存文件夹") { picking = true }.frame(minHeight: 48)
                    #endif
                } else { Text("当前会话未获独立导出权限。") }
                Button("取消", role: .cancel) { cancel() }.frame(minHeight: 48)
            } else {
                controls
            }
        }
        .disabled(busy)
        .onDisappear { cancel() }
        #if !os(macOS)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case let .success(folders) = result, folders.count == 1, let folder = folders.first, let ticket
            else { cancel(); return }
            busy = true
            Task { await export(ticket, to: .pickedFolder(folder)) }
        } onCancellation: { cancel() }
        #endif
    }

    @ViewBuilder private var controls: some View {
        TextField("开始日 YYYY-MM-DD", text: $options.from)
        TextField("截止日（不含） YYYY-MM-DD", text: $options.until)
        Picker("导出模式", selection: $options.mode) {
            Text("部分脱敏").tag(JournalCSV.Mode.masked)
            Text("完整明文").tag(JournalCSV.Mode.full)
        }
        Text("按所选次序输出。关闭再开启可将列移到最后。")
        ForEach(JournalCSV.Column.allCases, id: \.self) { column in
            let labels:[JournalCSV.Column:String]=[.merchant:"本机商户",.note:"本机备注",.paymentChannel:"本机支付渠道"]
            Toggle(labels[column] ?? column.rawValue, isOn: Binding(get: { options.columns.contains(column) }, set: { selected in
                options.columns.removeAll { $0 == column }
                if selected { options.columns.append(column) }
            }))
        }
        Button("预览导出范围与风险") {
            busy = true
            message = ""
            let attempt = generation, request = options, revision = journal.history.count
            Task {
                let result = try? await service.previewCSV(request, book: journal.bookID, revision: revision)
                guard generation == attempt else {
                    if let result { await service.cancelCSV(result) }
                    return
                }
                ticket = result
                busy = false
                if result == nil { message = "请检查区间、列和标识符，或重新读取账本。" }
            }
        }.disabled(options.columns.isEmpty).frame(minHeight: 48)
    }

    private func cancel() {
        generation = UUID()
        if let ticket {
            ticket.invalidate()
            Task { await service.cancelCSV(ticket) }
        }
        ticket = nil
        busy = false
        message = ""
    }

    private func export(_ current: JournalCSV.Ticket, to target: CSVSaveTarget) async {
        guard current === ticket else { return }
        let result: Void? = try? await service.confirmCSVFromNativeView(current, target: target)
        guard current === ticket else { return }
        ticket = nil
        busy = false
        message = result == nil ? "未导出，请重新预览。" : "已保存 CSV。"
    }
}
