#if FINANCE_ISOLATED_TESTS
import Foundation

// The native page holds this one-use request. No card or financial values enter the tool channel.
actor ProtectedMonthQuestion {
    enum Source:Sendable {
        case live(FinanceService,ImportSendAccess)
        case branch(WritableBranches)
        func read(_ period:String) async throws -> [EntityStream.Month] {
            switch self {
            case .live(let service,let access): try await service.monthHistory(period,access:access)
            case .branch(let branches): try await branches.localMonths(period)
            }
        }
    }
    private struct Request {
        let token:String
        let source:Source
        let report:EntityStream.Month
        let version:Int
        let metric:EntityStream.Month.Metric
        let page:Int
        let expires:ContinuousClock.Instant
    }
    private var current:Request?
    private var generation=0

    private func check(_ request:Request,_ stamp:Int) async throws {
        try Task.checkCancellation()
        let versions=try await request.source.read(request.report.period)
        guard generation==stamp,request.expires>ContinuousClock.now,
              versions.indices.contains(request.version-1),
              versions[request.version-1]==request.report else { throw FinanceError.stale }
        try Task.checkCancellation()
    }
    func prepare(_ source:Source,report:EntityStream.Month,version:Int,metric:EntityStream.Month.Metric,page:Int) async throws -> String {
        cancel()
        guard version>0,(0...100000).contains(page) else { throw FinanceError.invalid }
        let request=Request(token:financeID(),source:source,report:report,version:version,metric:metric,page:page,
                            expires:ContinuousClock.now.advanced(by:.seconds(60)))
        try await check(request,generation)
        current=request
        return request.token
    }
    func cancel() {
        generation+=1
        current=nil
    }
    func answer(_ token:String) async throws -> String {
        let saved=current
        cancel()
        guard let request=saved,request.token==token else { throw FinanceError.denied }
        let report=request.report, metric=request.metric
        let prefix="\(report.period) · 第 \(request.version) 版 · \(metric.rawValue) · \(report.currency.rawValue) 最小单位"
        let result:String
        if request.page==0 {
            result=prefix+"\n"+String(report.amount(metric))
        } else {
            let rows=report.contributions[metric] ?? []
            let start=(request.page-1)*20
            guard rows.indices.contains(start) || (rows.isEmpty && start==0) else { throw FinanceError.invalid }
            let entries=rows.dropFirst(start).prefix(20).map { "\($0.day) · \($0.amount)\n流水 \($0.id)\n操作 \($0.operation)" }
            result=prefix+" · 第 \(request.page) 页\n"+(entries.isEmpty ? "没有非零分录" : entries.joined(separator:"\n"))
        }
        try await check(request,generation)
        return result
    }
}

#if canImport(SwiftUI)
import SwiftUI

struct ProtectedMonthQuestionView:View {
    let source:ProtectedMonthQuestion.Source
    let report:EntityStream.Month
    let version:Int
    @State private var questions=ProtectedMonthQuestion()
    @State private var metric=EntityStream.Month.Metric.expense
    @State private var page="1"
    @State private var details=false
    @State private var token:String?
    @State private var result=""
    @State private var generation=0
    @State private var busy=false
    @Environment(\.scenePhase) private var phase
    private func clear() {
        generation+=1
        result=""
        token=nil
        let prior=questions
        questions=ProtectedMonthQuestion()
        Task { await prior.cancel() }
    }
    private func run() {
        guard !busy else { return }
        let stamp=generation
        let prior=token
        let actorRef=questions
        busy=true
        token=nil
        result=""
        Task {
            defer { busy=false }
            do {
                if let prior {
                    let value=try await actorRef.answer(prior)
                    if stamp==generation { result=value }
                } else {
                    let number=details ? Int(page) ?? 0 : 0
                    guard !details || number>0 else { throw FinanceError.invalid }
                    let ticket=try await actorRef.prepare(source,report:report,version:version,metric:metric,page:number)
                    if stamp==generation { token=ticket }
                }
            } catch {
                if stamp==generation { result="请核对版本、授权及页码后重试。" }
            }
        }
    }
    var body:some View {
        DisclosureGroup("本机单次核算") {
            Picker("指标",selection:$metric) {
                ForEach(EntityStream.Month.Metric.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("仅查看所选页的依据",isOn:$details).frame(minHeight:48)
            if details { TextField("页码（每页最多 20 条）",text:$page) }
            if token != nil {
                Text("\(report.period) · 第 \(version) 版 · \(metric.rawValue) · "+(details ? "第 \(page) 页依据":"仅汇总")+"。仅本次本机显示，不外发。")
            }
            Button(token==nil ? "预览授权" : "确认本次授权并显示") { run() }.frame(minHeight:48)
            Button("清除") { clear() }.frame(minHeight:48)
            if !result.isEmpty { Text(result) }
        }
        .disabled(busy).privacySensitive()
        .onChange(of:metric) { _,_ in clear() }
        .onChange(of:details) { _,_ in clear() }
        .onChange(of:page) { _,_ in clear() }
        .onChange(of:report) { _,_ in clear() }
        .onChange(of:phase) { _,value in if value != .active { clear() } }
        .onDisappear { clear() }
    }
}
#endif
#endif
