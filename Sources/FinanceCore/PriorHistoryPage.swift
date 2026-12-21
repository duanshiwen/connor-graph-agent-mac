#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

struct PriorHistoryPage: View {
    let service: FinanceService
    let live: WritableBranches
    @Environment(\.scenePhase) private var scene
    @State private var previous: WritableBranches?
    @State private var epoch=""
    @State private var consent=false
    @State private var material=""
    @State private var generated=""
    @State private var expires=ContinuousClock.now
    @State private var preview:WritableBranches.Preview?
    @State private var status=""
    @State private var importing=false
    @State private var exporting=false
    @State private var continuing=false
    @State private var output:EncryptedJournalFile?
    @State private var busy=false
    @State private var generation=0

    private func clear() {
        generation += 1
        if let previous { Task { try? await previous.close() } }
        previous=nil
        consent=false
        material=""
        generated=""
        preview=nil
        output=nil
        status=""
        continuing=false
    }

    private func run(_ work:@escaping @MainActor () async throws -> Void) {
        guard !busy,scene == .active else { return }
        let version=generation
        busy=true
        Task {
            defer { busy=false;material="" }
            do {
                try await work()
                if version != generation || scene != .active { clear() }
            } catch {
                preview=nil
                generated=""
                status="无法完成操作。请检查旧代次、恢复码、文件和解锁状态。"
                if version != generation || scene != .active { clear() }
            }
        }
    }

    var body:some View {
        List {
            Text("独立离线库只接受本账本旧代的冻结发送历史。不会接入当前账本、核对新收件或恢复发送权限。")
            if let previous {
                Text("原代次 "+epoch)
                if let preview {
                    Text(preview.projectionDetail)
                    Text("冻结发送记录 "+String(preview.summary.frozenCount)+" 条")
                    Button("确认在旧代离线库切换") {
                        run {
                            try await previous.confirm(preview.token)
                            self.preview=nil
                            status=try await previous.localSummary()
                        }
                    }.frame(minHeight:48)
                    Button("取消") { self.preview=nil }.frame(minHeight:48)
                } else {
                    SecureField("恢复码",text:$material)
                    if generated.isEmpty {
                        Button("选择冻结发送历史并预览") { importing=true }.disabled(material.isEmpty).frame(minHeight:48)
                        Button("预览切回旧代上一副本") {
                            run { preview=try await previous.prepareRollback(material:material) }
                        }.disabled(material.isEmpty).frame(minHeight:48)
                        Button("在旧代离线库中续记") { material="";continuing=true }.frame(minHeight:48)
                        Button("生成旧代复导专用恢复码") {
                            generated=BackupContainer.newRecoveryMaterial()
                            expires=ContinuousClock.now.advanced(by:.seconds(300))
                            material=""
                        }.frame(minHeight:48)
                    } else {
                        Text(generated).textSelection(.enabled)
                        Text("请分开保管恢复码并在五分钟内重新输入。文件保留原代次及冻结记录。")
                        Button("确认导出旧代加密历史") {
                            run {
                                guard material==generated,ContinuousClock.now<expires else { throw FinanceError.stale }
                                generated=""
                                let bytes=try await previous.exportGraphs(material:material,includeFrozen:true)
                                guard self.previous === previous,ContinuousClock.now<expires,scene == .active else { throw FinanceError.stale }
                                output=EncryptedJournalFile(bytes)
                                exporting=true
                            }
                        }.frame(minHeight:48)
                    }
                }
                Button("退出旧代离线库") { clear() }.frame(minHeight:48)
            } else {
                TextField("原备份代次",text:$epoch).onChange(of:epoch) { _,_ in consent=false }
                Toggle("同意单独打开旧代离线库",isOn:$consent)
                Button("打开离线库") {
                    run { previous=try await live.openPrior(epoch,consent:consent) }
                }.disabled(!consent || epoch.isEmpty).frame(minHeight:48)
            }
            Text(status)
        }
        .disabled(busy)
        .privacySensitive()
        .fileImporter(isPresented:$importing,allowedContentTypes:[.data]) { result in
            guard let previous,let url=try? result.get() else { material="";return }
            run {
                let data=try await service.pickedBackupData(url)
                let template=try await service.snapshot()
                preview=try await previous.prepareGraphs([data],material:material,template:template,includeFrozen:true)
            }
        }
        .fileExporter(isPresented:$exporting,document:output,contentType:.data,defaultFilename:"OfflineHistory.cnfb") { _ in output=nil }
        .sheet(isPresented:$continuing) { if let previous { BranchEntryPage(branches:previous) } }
        .onChange(of:scene) { _,phase in if phase == .background { clear() } }
        .onDisappear { clear() }
    }
}
#endif
