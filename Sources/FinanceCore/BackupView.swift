import SwiftUI
import UniformTypeIdentifiers

struct EncryptedJournalFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data

    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws { throw FinanceError.unsupported }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

extension FinanceService {
    func inspectPickedBackup(_ url: URL, material: String) throws -> RestoreDraft {
        try prepareReadOnlyRestore(pickedBackupData(url), material: material)
    }

    func inspectPickedOriginalBackup(_ url: URL, material: String) throws -> OriginalPreview {
        try prepareOriginalRestore(pickedBackupData(url), material: material)
    }

    func pickedBackupData(_ url: URL) throws -> Data {
        try session.authorized(writing: true) {}
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw FinanceError.denied }
        defer { url.stopAccessingSecurityScopedResource() }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize,
              (69...BackupContainer.maximumFileBytes).contains(size) else { throw FinanceError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: BackupContainer.maximumFileBytes + 1), data.count == size
        else { throw FinanceError.corrupt }
        return data
    }
}

struct BackupView: View {
    let service: FinanceService
    let hidden: Bool
    #if FINANCE_ISOLATED_TESTS
    var entityAccess: ImportSendAccess? = nil
    @State private var includeDispatch=false
    #endif
    @State private var draft: FinanceService.BackupDraft?
    @State private var file: EncryptedJournalFile?
    @State private var inspection: FinanceService.RestoreDraft?
     @State private var copies: [String] = []
     @State private var opened: ReadOnlyRestore?
    @State private var material = ""
    @State private var donorMaterial = ""
    @State private var donor = ""
    @State private var switching: FinanceService.RestoreDraft?
    @State private var previous: String?
    @State private var selected: String?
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
                    Text("可单独备份本机业务日志，或同时带上当前账本的全部本机原件。总载荷最多 16 MiB，不包含设备授权或审批。请分开保管文件和恢复码。")
                    if !message.isEmpty { Text(message) }
                    if let draft {
                        summary(draft.preview)
                        Text("请单独记录恢复码，丢失后无法找回。请在五分钟内重新输入确认。")
                        Text(draft.material).font(.system(.body, design: .monospaced))
                        SecureField("重新输入恢复码", text: $material)
                        Button("确认并选择保存位置") { save(draft) }
                            .disabled(material.isEmpty).frame(minHeight: 48)
                        #if FINANCE_ISOLATED_TESTS
                        if draft.preview.dispatchCount==0 && entityAccess != nil && draft.preview.originalIDs == nil && draft.preview.frozenInputCount>0 {
                            Text("也可仅导出共享操作、复核输入和冻结月报。均不含普通账、原件和授权。")
                            Button("确认仅导出共享历史，不含发送记录") { save(draft,shared:true) }
                                .disabled(material.isEmpty).frame(minHeight:48)
                            if draft.preview.frozenCount>0 {
                                Button("确认共享历史另含冻结发送密文及回执标记") { save(draft,shared:true,frozen:true) }
                                    .disabled(material.isEmpty).frame(minHeight:48)
                            }
                        }
                        #endif
                        Button("取消", role: .cancel) { clear() }.frame(minHeight: 48)
                    } else if inspection == nil && opened == nil && switching == nil {
                        #if FINANCE_ISOLATED_TESTS
                        if entityAccess != nil {
                            Toggle("同时备份普通流水和导入发送历史（只读，不恢复发送权限）",isOn:$includeDispatch)
                        }
                        #endif
                        Button("备份日志和本机原件") { begin(includingOriginals: true) }.frame(minHeight: 48)
                        Button("仅备份日志") { begin(includingOriginals: false) }.frame(minHeight: 48)
                        Text("联合备份仅供相同账号和账本隔离核验，不能替代完整换机恢复。若原件损坏、缺块或超出限制，联合备份将停止。")
                    }
                }
                if draft == nil {
                    if let inspection {
                        Section("隔离恢复预览") {
                            summary(inspection.preview)
                            Text("确认后新建隔离只读副本。随附原件保留原编号，仅限核验。不复制授权和来源密钥，不覆盖原账本，也不会同步。重开时仍需原恢复码。")
                            Button("确认恢复到新只读副本") { restore(inspection.id) }.frame(minHeight: 48)
                            Button("取消", role: .cancel) { clear() }.frame(minHeight: 48)
                        }
                    } else if let review = switching {
                        Section("切换隔离只读副本") {
                            summary(review.preview)
                            Text("仅在本次解锁期间查看。不会更改活动账本，不会恢复发送权限。")
                            SecureField("再次输入目标副本恢复码", text: $material)
                            Button("确认切换") { confirmSwitch(review.id) }
                                .disabled(material.isEmpty).frame(minHeight: 48)
                            Button("取消") { switching = nil; material = ""; Task { await service.cancel() } }
                                .frame(minHeight: 48)
                        }
                    } else if let opened {
                        Section("只读副本 · " + String(opened.id.prefix(8))) {
                            summary(opened.summary)
                            if selected == nil && !opened.summary.olderEpoch && copies.count > 1 &&
                                (!opened.summary.missingDocuments.isEmpty || !opened.summary.historicalMissing.isEmpty) {
                                supplementControls(opened)
                            }
                            Button("关闭副本") { clear() }.frame(minHeight: 48)
                        }
                        if selected != nil {
                            Section("切换只读副本") {
                                SecureField("目标副本恢复码", text: $material)
                                if let previous {
                                    Button("回滚至 " + String(previous.prefix(8))) { previewSwitch(previous, rollback: true) }
                                        .disabled(material.isEmpty).frame(minHeight: 48)
                                }
                                switchButtons
                            }
                        }
                        if !opened.originalDigests.isEmpty {
                            Section("已核验原件 · SHA-256") {
                                ForEach(opened.originalDigests.keys.sorted(), id: \.self) { id in
                                    if let digest = opened.originalDigests[id] {
                                        VStack(alignment: .leading) {
                                            Text(verbatim: id)
                                            Text(verbatim: digest.map { String(format: "%02x", $0) }.joined())
                                                .font(.system(.caption, design: .monospaced))
                                        }
                                    }
                                }
                            }
                        }
                        Section("账户余额") {
                            ForEach(opened.statement.balances.keys.sorted(), id: \.self) { name in
                                if let amount = opened.statement.balances[name] {
                                    LabeledContent(name, value: opened.summary.currency.display(amount))
                                }
                            }
                            ForEach(opened.statement.missingOpenings.sorted(), id: \.self) { name in
                                LabeledContent(name, value: "期初未知")
                            }
                        }
                    } else {
                        Section("核对与恢复") {
                            Text("输入恢复码，选择 Apple 备份文件进行预览，或重新打开下方的本机只读副本。")
                            SecureField("输入独立恢复码", text: $material)
                            Button("选择备份并核对") { choosing = true }
                                .disabled(material.isEmpty).frame(minHeight: 48)
                        }
                        if !copies.isEmpty {
                            Section("同代只读切换") { switchButtons }
                            Section("本机只读副本") {
                                ForEach(copies, id: \.self) { id in
                                    Button("打开副本 · " + String(id.prefix(8))) { reopen(id) }
                                        .disabled(material.isEmpty).frame(minHeight: 48)
                                }
                            }
                        }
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
        .task(id: hidden) {
             guard !hidden else { return }
             let ids = try? await service.readOnlyCopies()
             guard !Task.isCancelled else { return }
             copies = ids ?? []
         }
         .onChange(of: hidden) { if hidden { clear() } }
        .onDisappear { clear() }
    }

    @ViewBuilder private func summary(_ value: BackupSummary) -> some View {
        if !hidden, value.frozenInputCount > 0 {
            Text("冻结复核输入 \(value.frozenInputCount) 条，恢复时不会发送。")
            if let amount = value.frozenReview { Text("导入复核额 \(amount) 分，未计入当前账本。") }
        }
        if let ids = value.originalIDs {
            DisclosureGroup("随附本机原件 " + String(ids.count) + " 份") {
                ForEach(ids, id: \.self) { id in Text(verbatim: id) }
            }
        } else { Text("仅含日志，未包含原件。") }
        if value.olderEpoch { Text("来自旧代账本，仅限本机隔离只读。") }
        if value.dispatchCount>0 {
            Text("普通流水与导入发送历史 \(value.dispatchCount) 件，含回执游标 \(value.dispatchReceipts) 件。仅供查证。")
        }
        Text("流水 \(value.postingCount) 笔 · 操作 \(value.operationCount) 条 · 待封装 \(value.pendingCount) 条")
        if let net = value.netAssets {
            LabeledContent("账面净资产", value: value.currency.rawValue + " " + value.currency.display(net))
        } else { Text("期初未知，净资产不完整。") }
        Text("来源 \(value.sources.count) 个 · 银行已关联 \(value.bankTargets.count) 条 · 已解绑 \(value.detached.count) 条 · 待复核 \(value.unresolved.count) 条")
        RecoveryHistory(value: value).id(value.timeline.last?.id)
        if !value.pendingOperations.isEmpty { Text("待封装记录仅供核对，不会恢复发送权限。") }
        if !value.historicalMissing.isEmpty {
            DisclosureGroup("仅历史引用的缺件 \(value.historicalMissing.count) 份") {
                ForEach(value.historicalMissing, id: \.self) { id in Text(verbatim: id) }
            }
        }
        if value.missingSourceKey { Text("缺少来源身份密钥。") }
        if value.missingMappings { Text("部分历史导入只有摘要，缺失的渠道需重新指定。") }
        ForEach(value.mappings) { entry in
            DisclosureGroup(entry.version + " · " + entry.value.sourceAccount) {
                Text("费用分类 " + entry.value.expense)
                ForEach(entry.value.channels.keys.sorted(), id: \.self) { channel in
                    Text(channel + " → " + (entry.value.channels[channel] ?? ""))
                }
            }
        }
        ForEach(value.missingDocuments, id: \.self) { Text("缺少原件 · " + $0) }
    }

    private func clear() {
        #if FINANCE_ISOLATED_TESTS
        includeDispatch=false
        #endif
        generation = UUID()
        donor = ""
        donorMaterial = ""
        opened = nil
        switching = nil
        selected = nil
        previous = nil
        material = ""
        file = nil
        draft = nil
        inspection = nil
        message = ""
        busy = false
        Task { await service.endCopyReview(); await service.cancel() }
    }

    @ViewBuilder private var switchButtons: some View {
        ForEach(copies.filter { $0 != selected && $0 != previous }, id: \.self) { id in
            Button("预览切换至 " + String(id.prefix(8))) { previewSwitch(id) }
                .disabled(material.isEmpty).frame(minHeight: 48)
        }
    }

    private func previewSwitch(_ id: String, rollback: Bool = false) {
        let token = generation
        busy = true
        Task {
            let result = try? await service.previewCopySwitch(id: id, material: material, rollback: rollback)
            guard token == generation else { return }
            material = ""
            busy = false
            switching = result
            message = result == nil ? "请核对恢复码、账本与代次。" : ""
        }
    }

    private func confirmSwitch(_ ticket: String) {
        let token = generation
        busy = true
        Task {
            let result = try? await service.confirmCopySwitch(ticket, material: material)
            guard token == generation else { return }
            switching = nil
            material = ""
            busy = false
            guard let result else { message = "副本或授权已变化，请重新预览。"; return }
            opened = result.view
            previous = result.previous
            selected = result.view.id
            message = "仅在本次会话查看所选只读副本。"
        }
    }

    @ViewBuilder private func supplementControls(_ target: ReadOnlyRestore) -> some View {
        Picker("补件来源", selection: $donor) {
            Text("选择同账本的联合副本").tag("")
            ForEach(copies.filter { $0 != target.id }, id: \.self) { id in
                Text(verbatim: id).tag(id)
            }
        }
        SecureField("当前副本恢复码", text: $material)
        SecureField("来源副本恢复码", text: $donorMaterial)
        Text("只补入当前或历史记录引用的缺件。确认后另存新副本，沿用当前副本恢复码。")
        Button("预览补件") { supplement(target.id) }
            .disabled(donor.isEmpty || material.isEmpty || donorMaterial.isEmpty).frame(minHeight: 48)
    }

    private func supplement(_ id: String) {
        let token = generation
        busy = true
        Task {
            let result = try? await service.prepareSupplement(target: id, material: material,
                                                              donor: donor, donorMaterial: donorMaterial)
            guard token == generation else { return }
            material = ""
            donorMaterial = ""
            donor = ""
            busy = false
            guard let result else {
                message = "未补入原件。请检查恢复码、账本、代次和所缺原件。"
                return
            }
            opened = nil
            inspection = result
            message = "已核对补件，确认后保存为独立副本。"
        }
    }

    private func restore(_ id: String) {
        let token = generation
        busy = true
        Task {
            do {
                try await service.confirmReadOnlyRestore(id: id)
                guard token == generation else { return }
                copies.append(id)
                message = "已新建只读副本 · " + String(id.prefix(8)) + "。可输入原恢复码再次打开。"
            } catch {
                guard token == generation else { return }
                message = "未能恢复，请检查可用空间、授权和预览有效期。原账本未改动。"
            }
            inspection = nil
            busy = false
        }
    }

    private func reopen(_ id: String) {
        let token = generation
        busy = true
        Task {
            let result = try? await service.openReadOnlyCopy(id: id, material: material)
            guard token == generation else { return }
            material = ""
            busy = false
            opened = result
            message = result == nil ? "无法验证副本或恢复码。" : ""
        }
    }

    private func begin(includingOriginals: Bool) {
        let token = generation
        busy = true
        material = ""
        message = ""
        inspection = nil
        Task {
            #if FINANCE_ISOLATED_TESTS
            let result = try? await service.beginReviewedBackup(includingOriginals: includingOriginals, access: entityAccess,includeDispatch:includeDispatch)
            #else
            let result = try? await service.beginLocalBackup(includingOriginals: includingOriginals)
            #endif
            guard token == generation else { return }
            busy = false
            draft = result
            if result == nil { message = "未能校验账本或没有权限，未导出文件。" }
        }
    }

    private func save(_ draft: FinanceService.BackupDraft,shared:Bool=false,frozen:Bool=false) {
        let token = generation
        busy = true
        Task {
            #if FINANCE_ISOLATED_TESTS
            let data:Data?
            if shared {
                data=try? await service.confirmSharedHistory(id:draft.id,reentered:material,includeFrozen:frozen)
            } else {
                data=try? await service.confirmLocalBackup(id:draft.id,reentered:material)
            }
            #else
            let data = try? await service.confirmLocalBackup(id: draft.id, reentered: material)
            #endif
            guard token == generation else { return }
            busy = false
            material = ""
            guard let data else {
                message = "请检查恢复码、预览有效期、原件完整性和备份大小后重试。"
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

private struct RecoveryHistory: View {
    let value: BackupSummary
    @State private var page = 0

    var body: some View {
        if value.reviewClaims { Text("报销引用已变化，待复核。") }
        ForEach(value.outstanding.keys.sorted(), id: \.self) { id in
            if let amount = value.outstanding[id] {
                LabeledContent("报销待收 · " + id, value: value.currency.display(amount))
            }
        }
        if value.costMismatch { Text("持仓成本与账面余额不符。") }
        ForEach(value.positions, id: \.key) { p in
            DisclosureGroup(p.key.account + " · " + p.key.instrument) {
                LabeledContent("剩余成本", value: value.currency.display(p.cost))
                LabeledContent("已实现", value: value.currency.display(p.realized))
                LabeledContent("股息", value: value.currency.display(p.dividends))
            }
        }
        if !value.timeline.isEmpty {
            DisclosureGroup("操作历史") {
                let pages = (value.timeline.count + 24) / 25
                HStack {
                    Button("上一页") { page -= 1 }.disabled(page == 0).frame(minHeight: 48)
                    Text("\(page + 1) / \(pages)")
                    Button("下一页") { page += 1 }.disabled(page + 1 >= pages).frame(minHeight: 48)
                }.buttonStyle(.borderless)
                ForEach(Array(value.timeline.dropFirst(page * 25).prefix(25))) { entry in
                    VStack(alignment: .leading) {
                        Text(entry.action + (entry.pending ? " · 原日志待封装" : "")).bold()
                        Text(entry.date, format: .dateTime.year().month().day().hour().minute())
                        Text("流水 \(entry.changes) 笔 · 冲销 \(entry.reversals) 笔")
                        Text(entry.id).font(.caption)
                    }
                }
            }
        }
    }
}
