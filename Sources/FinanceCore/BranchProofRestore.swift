#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI
import UniformTypeIdentifiers

struct BranchProofRestore:View {
    let branches:WritableBranches
    @Environment(\.scenePhase) private var scene
    @State private var proof=""
    @State private var code=""
    @State private var picking=false
    @State private var busy=false
    @State private var result=""
    @State private var generation=0
    @State private var pending:(FinanceService,String,String)?

    private func clear() {
        generation+=1
        if let (service,id,_)=pending { Task { await service.cancelOriginal(id) } }
        pending=nil
        code=""
        proof=""
        result=""
    }
    private func inspect(_ url:URL) {
        guard !busy else { return }
        let material=code,id=proof,stamp=generation
        code=""
        busy=true
        Task {
            defer { busy=false }
            do {
                let service=try await branches.current()
                let raw=try await service.pickedBackupData(url)
                guard generation==stamp else { return }
                let preview=try await service.prepareProofOriginal(raw,material:material,proof:id)
                guard generation==stamp else { await service.cancelOriginal(preview.id); return }
                pending=(service,preview.id,id)
                result="本次核对相符 · 原件 \(preview.byteCount) 字节。确认后仅加密保存到当前副本，不会修改流水或发送。"
            } catch { if generation==stamp { result="请核对选择的原件、凭证版本与恢复码。" } }
        }
    }
    private func commit() {
        guard let (service,id,link)=pending,!busy else { return }
        let stamp=generation
        pending=nil
        busy=true
        Task {
            defer { busy=false }
            do {
                guard try await branches.current() === service,generation==stamp else { throw FinanceError.stale }
                try await service.confirmProofOriginal(id)
                try await branches.verifyLocalProof(link,document:id)
                if generation==stamp { result="已保存并复核原件 "+id+"。再次查看需重新核验。" }
            } catch {
                await service.cancelOriginal(id)
                if generation==stamp { result="未能完成确认，请重新核对原件列表。" }
            }
        }
    }
    var body:some View {
        DisclosureGroup("从单件备份补齐凭证") {
            if pending==nil {
                TextField("有效凭证关联编号",text:$proof).frame(minHeight:48)
                SecureField("单件原件恢复码",text:$code).frame(minHeight:48)
                Button("选择单件备份并核对") { result=""; picking=true }
                    .disabled(proof.isEmpty || code.isEmpty).frame(minHeight:48)
            } else {
                Text("凭证 "+proof)
                Button("确认仅保存到当前副本") { commit() }.frame(minHeight:48)
            }
            if !result.isEmpty { Text(result).textSelection(.enabled) }
            Button("取消并清空") { clear() }.frame(minHeight:48)
        }
        .privacySensitive().disabled(busy)
        .fileImporter(isPresented:$picking,allowedContentTypes:[.data]) { picked in
            guard let url=try? picked.get() else { clear();return }
            inspect(url)
        }
        .onChange(of:scene) { _,value in if value == .background { clear() } }
        .onDisappear { clear() }
    }
}
#endif
