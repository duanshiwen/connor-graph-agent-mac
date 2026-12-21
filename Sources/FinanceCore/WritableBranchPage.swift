#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

struct WritableBranchPage: View {
    let service: FinanceService
    let branches: WritableBranches
    @State private var key = ""
    @State private var preview: WritableBranches.Preview?
    @State private var message = ""
    @State private var picking = false
    @State private var busy = false
    @State private var child: FinanceViewModel?
    @State private var generation = 0

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        let token = generation
        Task {
            defer { busy = false; key = "" }
            do {
                try await operation()
                if generation != token { clear() }
            } catch {
                clear()
                message = "请核对恢复码、同代备份、映射和原件完整性，重新预览。"
            }
        }
    }

    private func clear() {
        generation += 1
        key = ""
        preview = nil
        message = ""
        child?.lock()
        child = nil
    }

    var body: some View {
        List {
            Text("仅恢复同代合成联合备份。写入独立目录，保留当前账本，不继承同步权限。")
            if let preview {
                let summary = preview.summary
                Text("待封装 \(summary.pendingCount) 项，冻结密文 \(summary.frozenCount) 条，其中待核对 \(summary.frozenAwaiting) 条、原设备已核验 \(summary.frozenVerified) 条。仅保留历史，不发送。")
                Text("操作 \(summary.operationCount) 项 · 有效流水 \(summary.postingCount) 笔 · 原件 \(summary.originalIDs?.count ?? 0) 件")
                Button(preview.rollback ? "确认切回前一分支" : "确认切换到可写副本") {
                    perform {
                        try await branches.confirm(preview.token)
                        self.preview = nil
                        message = "已切换独立分支。"
                    }
                }.frame(minHeight: 48)
                Button("取消") { clear() }.frame(minHeight: 48)
            } else {
                SecureField("恢复码", text: $key).frame(minHeight: 48)
                Button("选择联合备份并预览") { picking = true }.disabled(key.isEmpty).frame(minHeight: 48)
                Button("用前一分支的恢复码预览切回") {
                    perform { preview = try await branches.prepareRollback(material: key) }
                }.disabled(key.isEmpty).frame(minHeight: 48)
                Button("进入已选分支") {
                    perform {
                        let active = try await branches.current()
                        child = FinanceViewModel(service: active)
                    }
                }.frame(minHeight: 48)
            }
            if !message.isEmpty { Text(message) }
        }
        .disabled(busy)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard let url = try? result.get() else { key = ""; return }
            perform {
                let data = try await service.pickedBackupData(url)
                preview = try await branches.prepare(data, material: key)
            }
        }
        .sheet(isPresented: Binding(get: { child != nil }, set: { if !$0 { clear() } })) {
            if let child { FinanceWorkspace(model: child, selectedMail: nil).frame(minWidth: 300, minHeight: 360) }
        }
        .onDisappear { clear() }
        .privacySensitive()
    }
}
#endif
