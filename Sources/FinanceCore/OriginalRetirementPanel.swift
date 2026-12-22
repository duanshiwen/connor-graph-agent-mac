#if FINANCE_ISOLATED_TESTS
import SwiftUI

struct OriginalRetirementPanel:View {
    let service:FinanceService
    let access:ImportSendAccess
    let transport:SyntheticFinancePull?
    let ids:[String]
    @State private var selected=""
    @State private var draft:FinanceService.RetirementReview?
    @State private var message=""
    @State private var running=false
    var body:some View {
        Section("原件删除与同步撤回") {
            Text("先核对全部引用。删除会撤回关联和原号副本，历史账务保留。仅本机保留要求完整副本，原号同样停止同步。")
            Picker("原件",selection:$selected) {
                Text("请选择").tag("")
                ForEach(ids,id:\.self) {id in Text(id).tag(id)}
            }
            if let draft {
                Text(draft.action=="delete" ? "确认删除该原件" : "确认只保留本机只读副本")
                Text("当前引用 \(draft.references.count) 项")
                ForEach(draft.references,id:\.self) {Text($0)}
                Button("确认撤回原号",role:.destructive) {
                    running=true
                    Task {
                        do {try await service.confirmOriginalRetirement(draft.ticket,access:access);message="本机已撤回，远端待同步。"}
                        catch {message="未提交，请重新核对引用、原件和授权。"}
                        self.draft=nil;running=false
                    }
                }.frame(minHeight:48)
                Button("取消") {cancel()}.frame(minHeight:48)
            } else {
                ForEach(["delete","local"],id:\.self) {action in
                    Button(action=="delete" ? "预览删除与引用" : "预览只保留本机") {
                        running=true
                        Task {
                            do {draft=try await service.reviewOriginalRetirement(selected,action:action,access:access)}
                            catch {message="无法核实完整副本、全部引用或同步进度。"}
                            running=false
                        }
                    }.frame(minHeight:48).disabled(selected.isEmpty)
                }
            }
            if let transport {
                Button("重试已确认的撤回同步") {
                    running=true
                    Task {
                        do {try await service.retryOriginalRetirements(access:access,transport:transport);message="已核验标记回执和远端删除确认。"}
                        catch {message="远端尚未确认，原密文保留待重试。"}
                        running=false
                    }
                }.frame(minHeight:48)
            }
            if !message.isEmpty {Text(message)}
        }
        .disabled(running)
        .onChange(of:selected) {_,_ in cancel()}
        .onDisappear {cancel()}
    }
    private func cancel() {
        if let draft {Task {await service.cancelOriginalRetirement(draft.ticket)}}
        draft=nil
    }
}
#endif