#if canImport(SwiftUI) && canImport(Security)
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class PortableModel {
    private let service: FinanceService
    private var generation = UUID()
    private var selected: PortableFolder?
    private(set) var slots: [PortableSlot] = []
    private(set) var inspection: PortableInspection?
    private(set) var opened: PortableReview?
    private(set) var busy = false
    private(set) var message = ""
    var material = ""
    var epoch = ""

    init(service: FinanceService) { self.service = service }

    func clear() {
        if let id = inspection?.review.id {
            Task { await service.cancelPortable(id) }
        }
        generation = UUID()
        selected = nil
        inspection = nil
        opened = nil
        slots = []
        busy = false
        message = ""
        material = ""
        epoch = ""
    }

    func refresh() async {
        let token = generation
        do {
            let values = try await service.portableSlots()
            if token == generation, !Task.isCancelled { slots = values }
        } catch {
            if token == generation { message = "无法读取本机隔离副本。" }
        }
    }

    func inspect(_ input: PortableFolder) async {
        guard !busy, inspection == nil, opened == nil, !material.isEmpty, !epoch.isEmpty else { return }
        let token = generation, code = material
        busy = true
        material = ""
        message = ""
        defer { if token == generation { busy = false } }
        do {
            let plan = try await service.inspectFolder(input, epoch: epoch, material: code)
            guard token == generation, !Task.isCancelled else {
                await service.cancelPortable(plan.review.id)
                return
            }
            inspection = plan
            if plan.ready { selected = input }
        } catch {
            if token == generation { message = "无法验证目录、恢复码或当前账本。请核对来源代际、文件和原件格式。" }
        }
    }

    func confirm() async {
        guard !busy, let selected, let inspection, inspection.ready, !material.isEmpty else { return }
        let token = generation, code = material
        material = ""
        busy = true
        defer { if token == generation { busy = false } }
        do {
            let result = try await service.confirmFolder(inspection.review.id, folder: selected, material: code)
            guard token == generation, !Task.isCancelled else { return }
            self.selected = nil
            self.inspection = nil
            opened = result
            message = "已保存隔离只读副本。"
        } catch {
            guard token == generation else { return }
            self.selected = nil
            self.inspection = nil
            message = "未能确认，请检查文件、恢复码、权限和可用空间，重新预览。"
        }
    }

    func reopen(_ slot: PortableSlot) async {
        guard !busy, !slot.damaged, slots.contains(slot), inspection == nil, opened == nil,
              !material.isEmpty, !(slot.epoch ?? epoch).isEmpty else { return }
        let token = generation, code = material
        material = ""
        message = ""
        busy = true
        defer { if token == generation { busy = false } }
        do {
            let value = try await service.openPortable(slot.id, epoch: slot.epoch ?? epoch, material: code)
            if token == generation, !Task.isCancelled { opened = value }
        } catch {
            if token == generation { message = "无法核验只读副本，请检查来源代际和恢复码。" }
        }
    }
}

struct PortableWorkspace: View {
    let hidden: Bool
    @State private var model: PortableModel
    @State private var format = PortableFolder.Format.complete
    @State private var choosing = false
    @State private var task: Task<Void, Never>?

    init(service: FinanceService, hidden: Bool) {
        self.hidden = hidden
        _model = State(initialValue: PortableModel(service: service))
    }

    private func reset() {
        task?.cancel()
        task = nil
        choosing = false
        model.clear()
    }

    private func back() {
        reset()
        task = Task { await model.refresh() }
    }

    var body: some View {
        @Bindable var editor = model
        Form {
            if hidden {
                Text("显示金额后可核验只读副本。")
            } else {
                if model.busy { ProgressView("正在核验") }
                if !model.message.isEmpty { Text(model.message) }
                if let review = model.opened {
                    summary(review)
                    Button { back() } label: { Text("关闭副本").frame(minHeight: 48) }
                } else if let plan = model.inspection {
                    summary(plan.review)
                    if plan.ready {
                        Section("确认新建隔离只读副本") {
                            Text("请在五分钟内重新输入恢复码。确认时将再次读取并核验整组文件。")
                            SecureField("重新输入恢复码", text: $editor.material)
                            Button { task = Task { await model.confirm() } } label: {
                                Text("确认保存只读副本").frame(minHeight: 48)
                            }.disabled(model.material.isEmpty)
                        }
                    } else {
                        Section("原件不完整 · 请补齐后重新选择目录") {
                            ForEach(plan.review.missing, id: \.self) { id in
                                Text(verbatim: id)
                                if let gaps = plan.gaps[id], !gaps.isEmpty {
                                    Text("缺少或损坏的块编号 " + gaps.map(String.init).joined(separator: "、"))
                                } else { Text("缺少完整原件") }
                            }
                        }
                    }
                    Button(role: .cancel) { back() } label: { Text("取消预览").frame(minHeight: 48) }
                } else {
                    Section("本机隔离核验") {
                        Text("仅核验同一账号、同一账本的离线档案，不替换现账、不启用同步、不继承审批。")
                        TextField("来源代际（旧格式重开时也需填写）", text: $editor.epoch)
                        SecureField("独立恢复码", text: $editor.material)
                        Picker("输入格式", selection: $format) {
                            ForEach(PortableFolder.Format.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Text("目录须包含 ledger.cnfb 和 keyring.cnfb。")
                        Text(format == .complete ? "原件按原件编号命名，扩展名为 .cnfc。" :
                                "每件放在 parts 下以密文 SHA-256 命名的子目录，包含 manifest 与从 0 编号的块。")
                        Button { choosing = true } label: {
                            Label("选择恢复目录并预览", systemImage: "folder").frame(minHeight: 48)
                        }.disabled(model.material.isEmpty || model.epoch.isEmpty)
                    }
                    Section("已保存的只读副本") {
                        if model.slots.isEmpty { Text("尚无隔离副本。") }
                        ForEach(model.slots) { slot in
                            Text(verbatim: slot.id)
                            if slot.damaged { Text("本机保护信息无法验证。") }
                            else {
                                Button { task = Task { await model.reopen(slot) } } label: {
                                    Text(slot.epoch.map { "重新核验 · 来源代际 " + $0 } ?? "重新核验旧版副本").frame(minHeight: 48)
                                }.disabled(model.material.isEmpty || (slot.epoch == nil && model.epoch.isEmpty))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.busy)
        .privacySensitive()
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            guard !hidden, case let .success(url) = result else { return }
            let input = PortableFolder(picked: url, format: format)
            task = Task { await model.inspect(input) }
        }
        .task(id: hidden) { if hidden { reset() } else { await model.refresh() } }
        .onDisappear { reset() }
    }

    private func summary(_ review: PortableReview) -> some View {
        Section(review.olderEpoch ? "旧代档案 · 仅限隔离只读" : "隔离核验结果") {
            Text("来源代际 \(review.epoch) · 密钥版本 \(review.versions)")
            Text("操作 \(review.history) · 有效 \(review.active) · 冲突 \(review.conflicts)")
            Text("档案待发 \(review.pending) 条，不进入本机待发队列。")
            Text("已核验原件 \(review.verified) · 缺件 \(review.missing.count)")
            ForEach(review.balances.keys.sorted(), id: \.self) { account in
                if let amount = review.balances[account] {
                    LabeledContent(account, value: "CNY " + Currency.CNY.display(amount))
                }
            }
        }
    }
}
#endif
