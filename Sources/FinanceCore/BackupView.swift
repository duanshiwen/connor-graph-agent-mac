import SwiftUI
import UniformTypeIdentifiers

private struct EncryptedJournalFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data

    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws { throw FinanceError.unsupported }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

extension FinanceService {
    func inspectPickedBackup(_ url: URL, material: String) throws -> BackupSummary {
        try session.authorized {}
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
        defer { url.stopAccessingSecurityScopedResource() }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              (69...BackupContainer.maximumFileBytes).contains(size) else { throw FinanceError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: BackupContainer.maximumFileBytes + 1), data.count == size
        else { throw FinanceError.corrupt }
        return try previewLocalBackup(data, material: material)
    }
}

struct BackupView: View {
    let service: FinanceService
    let hidden: Bool
    @State private var draft: FinanceService.BackupDraft?
    @State private var file: EncryptedJournalFile?
    @State private var inspection: BackupSummary?
    @State private var material = ""
    @State private var message = ""
    @State private var saving = false
    @State private var choosing = false
    @State private var busy = false
    @State private var generation = UUID()

    var body: some View {
        Form {
            if hidden {
                Text("显示金额后可查看备份。")
            } else {
                Section("本机加密账本") {
                    Text("仅备份当前账本和本机业务日志，不含凭证原件、设备授权或审批。请分开保管文件和恢复码。")
                    if !message.isEmpty { Text(message) }
                    if let draft {
                        summary(draft.preview)
                        Text("请单独记录恢复码，丢失后无法找回。请在五分钟内重新输入确认。")
                        Text(draft.material).font(.system(.body, design: .monospaced))
                        SecureField("重新输入恢复码", text: $material)
                        Button("确认并选择保存位置") { save(draft) }
                            .disabled(material.isEmpty).frame(minHeight: 48)
                        Button("取消", role: .cancel) { clear() }.frame(minHeight: 48)
                    } else {
                        Button("准备加密备份") { begin() }.frame(minHeight: 48)
                    }
                }
                if draft == nil {
                    Section("隔离恢复预览") {
                        Text("只校验并重放当前账号的 Apple 备份，不覆盖本机账本，不上传。")
                        SecureField("输入独立恢复码", text: $material)
                        Button("选择备份并核对") { choosing = true }
                            .disabled(material.isEmpty).frame(minHeight: 48)
                        if let inspection { summary(inspection) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .privacySensitive()
        .disabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result { inspect(url) }
        }
        .fileExporter(isPresented: $saving, document: file, contentType: .data, defaultFilename: "Connor.cnfb") { outcome in
            file = nil
            switch outcome {
            case .success: message = "已导出加密账本。"
            case .failure: message = "未保存，请检查空间和权限。"
            }
        }
        .onChange(of: hidden) { if hidden { clear() } }
        .onDisappear { clear() }
    }

    @ViewBuilder private func summary(_ value: BackupSummary) -> some View {
        if value.olderEpoch { Text("此文件来自旧代账本，仅限隔离预览。") }
        Text("流水 \(value.postingCount) 笔 · 操作 \(value.operationCount) 条 · 待封装 \(value.pendingCount) 条")
        if let net = value.netAssets {
            LabeledContent("账面净资产", value: value.currency.rawValue + " " + value.currency.display(net))
        } else { Text("期初未知，净资产不完整。") }
        if value.missingSourceKey { Text("缺少来源身份密钥。") }
        if value.missingMappings { Text("仅有渠道映射摘要，重新导入时需重新指定。") }
        ForEach(value.missingDocuments, id: \.self) { Text("缺少原件 · " + $0) }
    }

    private func clear() {
        generation = UUID()
        material = ""
        file = nil
        draft = nil
        inspection = nil
        message = ""
        busy = false
        Task { await service.cancel() }
    }

    private func begin() {
        let token = generation
        busy = true
        material = ""
        message = ""
        inspection = nil
        Task {
            let result = try? await service.beginLocalBackup()
            guard token == generation else { return }
            busy = false
            draft = result
            if result == nil { message = "未能校验账本或没有权限，未导出文件。" }
        }
    }

    private func save(_ draft: FinanceService.BackupDraft) {
        let token = generation
        busy = true
        Task {
            let data = try? await service.confirmLocalBackup(id: draft.id, reentered: material)
            guard token == generation else { return }
            busy = false
            material = ""
            guard let data else {
                message = "恢复码不符、预览过期或备份超出限制，请重新准备。"
                self.draft = nil
                return
            }
            self.draft = nil
            file = EncryptedJournalFile(data)
            saving = true
        }
    }

    private func inspect(_ url: URL) {
        guard !hidden, !busy else { return }
        let token = generation
        busy = true
        inspection = nil
        Task {
            let value = try? await service.inspectPickedBackup(url, material: material)
            guard token == generation else { return }
            material = ""
            busy = false
            inspection = value
            message = value == nil ? "无法验证文件、账号或恢复码，账本未改动。" : "已在隔离区核对，账本未改动。"
        }
    }
}
