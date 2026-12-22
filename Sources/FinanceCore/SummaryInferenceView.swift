#if FINANCE_ISOLATED_TESTS
import SwiftUI
struct SummaryInferenceView:View {
    let service:FinanceService
    let journal:Journal
    @State private var available=false
    @State private var from=""
    @State private var until=""
    @State private var metrics=Set<FinanceService.Metric>()
    @State private var preview:FinanceService.ExplanationPreview?
    @State private var work:Task<Void,Never>?
    @State private var generation=UUID()
    @State private var busy=false
    @State private var failed=false
    var body:some View {
        Group {
        if available {
            Section("汇总隔离推理 · 单独授权") {
                Text("先授权读取所选区间指标，再预览提供方、临时事实与金额；确认后仅发送一次，不发送流水明细。")
                TextField("起始日期 YYYY-MM-DD",text:$from).frame(minHeight:48).disabled(busy || preview != nil)
                TextField("截止日期（不含） YYYY-MM-DD",text:$until).frame(minHeight:48).disabled(busy || preview != nil)
                ForEach(FinanceService.Metric.allCases,id:\.self) {metric in
                    Toggle(metric.rawValue,isOn:Binding(get:{metrics.contains(metric)},set:{on in
                        if on {metrics.insert(metric)} else {metrics.remove(metric)}
                    })).frame(minHeight:48).disabled(busy || preview != nil)
                }
                if let preview {ExplanationReview(service:service,preview:preview).frame(minHeight:360,maxHeight:520)}
                else {Button("单独授权读取并预览本次指标") {prepare()}.frame(minHeight:48).disabled(busy || metrics.isEmpty)}
                Button("取消并清除本次汇总") {clear()}.frame(minHeight:48)
                if failed {Text("本次汇总不可用，请检查区间、指标和独立权限。")}
            }
            .onChange(of:[from,until]) {_,_ in clear()}
            .onChange(of:journal.history.count) {_,_ in clear()}
            .onDisappear {clear()}
        }
        }.task {available=await service.canExplainSummaries()}
    }
    private func clear(){generation=UUID();work?.cancel();work=nil;busy=false;failed=false
        if let preview {Task {await service.cancelExplanation(preview)}};preview=nil}
    private func prepare(){
        work?.cancel();generation=UUID();let token=generation;let fields=metrics;busy=true;failed=false
        work=Task { @MainActor in
            do {
                let read=try await service.authorizeSummaryFromNativeView(scope:service.session.scope,book:journal.bookID)
                let send=try await service.authorizeInferenceFromNativeView(read)
                let draft=try await service.previewExplanation(send,from:from,until:until,metrics:fields)
                guard !Task.isCancelled,generation==token else {await service.cancelExplanation(draft);return}
                preview=draft
            } catch {if generation==token {failed=true}}
            if generation==token {busy=false}
        }
    }
}
#endif
