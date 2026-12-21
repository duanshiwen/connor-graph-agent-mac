#if FINANCE_ISOLATED_TESTS
import Foundation

// The native page holds this one-use request. No card or financial values enter the tool channel.
actor ProtectedMonthQuestion {
    enum Source:Sendable {
        case live(FinanceService,ImportSendAccess)
        case branch(WritableBranches)
        func identity() async throws -> UUID? {
            if case .branch(let branches)=self { return try await branches.questionGeneration() }
            return nil
        }
        func read(_ period:String) async throws -> [EntityStream.Month] {
            switch self {
            case .live(let service,let access): try await service.monthHistory(period,access:access)
            case .branch(let branches): try await branches.localMonths(period)
            }
        }
    }
    enum Metric:String,CaseIterable,Sendable {
        case income="当月收入",expense="当月费用",surplus="当月结余",net="期末净资产",debt="期末欠款",saving="期末预留",receivable="期末待收",unpaid="本期订阅未付金额（含延期）",refunds="当月退款"
    }
    private struct Request {
        let identity:UUID?
        let token:String
        let source:Source
        let report:EntityStream.Month
        let version:Int
        let metric:Metric
        let page:Int
        let expires:ContinuousClock.Instant
    }
    private var current:Request?
    private var generation=0

    private func check(_ request:Request,_ stamp:Int) async throws {
        try Task.checkCancellation()
        let versions=try await request.source.read(request.report.period)
        let generationID=try await request.source.identity()
        guard generationID==request.identity,generation==stamp,request.expires>ContinuousClock.now,
              versions.indices.contains(request.version-1),
              versions[request.version-1]==request.report else { throw FinanceError.stale }
        try Task.checkCancellation()
    }
    func prepare(_ source:Source,report:EntityStream.Month,version:Int,metric:Metric,page:Int) async throws -> String {
        cancel()
        guard version>0,(0...100000).contains(page) else { throw FinanceError.invalid }
        let stamp=generation
        let identity=try await source.identity()
        guard stamp==generation else { throw FinanceError.stale }
        let request=Request(identity:identity,token:financeID(),source:source,report:report,version:version,metric:metric,page:page,
                            expires:ContinuousClock.now.advanced(by:.seconds(60)))
        try await check(request,generation)
        current=request
        return request.token
    }
    func cancel() {
        generation+=1
        current=nil
    }
    static func refundAmount(_ report:EntityStream.Month,page:Int) throws -> String {
        guard (0...100000).contains(page) else { throw FinanceError.invalid }
        if page==0 {
            let total=report.refunds.reduce(Decimal.zero) { $0+Decimal($1.amount) }
            return "\n\(total)（已抵减费用）"
        }
        let start=(page-1)*20
        let rows=report.refunds.dropFirst(start).prefix(20).map { row in
            "\(row.date) · \(row.category) · 退款 \(row.amount)\n流水 \(row.id) · 版本 \(row.operation)\n原单 \(row.original) · 版本 \(row.originalOperation)"
        }
        guard !rows.isEmpty || page==1 else { throw FinanceError.invalid }
        return " · 第 \(page) 页\n"+(rows.isEmpty ? "当月无退款" : rows.joined(separator:"\n"))
    }

    static func unpaidAmount(_ report:EntityStream.Month,page:Int) throws -> String {
        guard (0...100000).contains(page) else { throw FinanceError.invalid }
        let plans=report.dues.values.filter { $0.fields[1]==report.period }.sorted { $0.fields[0]<$1.fields[0] }
        let start=max(0,page-1)*20
        var total:Int64=0, rows=[String]()
        for (index,plan) in plans.enumerated() {
            guard !plan.suspended else { throw FinanceError.stale }
            let f=plan.fields
            let value:Int64=(f[4]=="open" || f[4]=="delay") ? plan.amount : 0
            let (sum,overflow)=total.addingReportingOverflow(value)
            guard !overflow else { throw FinanceError.invalid }
            total=sum
            if page>0 && (start..<start+20).contains(index) {
                let payment=f[4]=="paid" ? "\n实付 \(f[5]) · 版本 \(f[6])" : ""
                rows.append("\(f[0]) · \(f[1]) · \(f[4]) · 到期 \(plan.date) · 原额 \(plan.amount) · 未付 \(value)"+payment)
            }
        }
        if page==0 { return "\n\(total)" }
        guard !rows.isEmpty || page==1 else { throw FinanceError.invalid }
        return " · 第 \(page) 页\n"+(rows.isEmpty ? "本期无订阅" : rows.joined(separator:"\n"))
    }
    static func savingAmount(_ report:EntityStream.Month,page:Int) throws -> String {
        let all=report.savings.keys.sorted().compactMap { report.savings[$0] }
        let active=all.filter { $0.reserved>0 }
        guard !all.isEmpty,active.allSatisfy({ !$0.suspended && !report.totals.missingOpenings.contains($0.fields[0]) &&
            report.totals.balances[$0.fields[0]]==$0.verified }) else { throw FinanceError.stale }
        if page==0 {
            guard !active.isEmpty else { return "\n期末预留 0，全部已释放。未重新核对账户余额。" }
            let reserved=active.reduce(Decimal.zero) { $0+Decimal($1.reserved) }
            let verified=active.reduce(Decimal.zero) { $0+Decimal($1.verified) }
            return "\n已分配账户核对余额 \(verified) − 预留 \(reserved) = 可分配 \(verified-reserved)。预留不改变净资产。"
        }
        guard (1...100000).contains(page) else { throw FinanceError.invalid }
        var rows=[String]()
        for plan in all {
            if plan.reserved==0 {
                rows.append(plan.fields[0]+" · 已释放")
                continue
            }
            rows.append("\(plan.fields[0]) · 已核对 \(plan.verified) · 预留 \(plan.reserved) · 可分配 \(plan.verified-plan.reserved)")
            for i in stride(from:4,to:plan.fields.count,by:2) { rows.append(plan.fields[i]+" · "+plan.fields[i+1]) }
            rows += plan.basis.map { "依据操作 "+$0 }
        }
        let start=(page-1)*20
        guard rows.indices.contains(start) else { throw FinanceError.invalid }
        return " · 第 \(page) 页\n"+rows.dropFirst(start).prefix(20).joined(separator:"\n")
    }
    func answer(_ token:String) async throws -> String {
        let saved=current
        cancel()
        guard let request=saved,request.token==token else { throw FinanceError.denied }
        let report=request.report, metric=request.metric
        let prefix="\(report.period) · 第 \(request.version) 版 · \(metric.rawValue) · \(report.currency.rawValue) 最小单位"
        let result:String
        if metric == .refunds {
            result=prefix+(try Self.refundAmount(report,page:request.page))
        } else if metric == .unpaid {
            result=prefix+(try Self.unpaidAmount(report,page:request.page))
        } else if metric == .receivable {
            guard let total=report.receivable else { throw FinanceError.stale }
            if request.page==0 {
                result=prefix+"\n期末待收 \(total)，垫付款扣除本版已收款，不重复计入净资产。"
            } else {
                let rows=report.claimRows
                let start=(request.page-1)*20
                guard rows.indices.contains(start) || (rows.isEmpty && start==0) else { throw FinanceError.invalid }
                result=prefix+" · 第 \(request.page) 页\n"+(rows.isEmpty ? "本版无关联垫付" : rows.dropFirst(start).prefix(20).joined(separator:"\n"))
            }
        } else if metric == .saving {
            result=prefix+(try Self.savingAmount(report,page:request.page))
        } else if let amount=EntityStream.Month.Metric(rawValue:metric.rawValue),report.available(amount) {
            if request.page==0 {
                result=prefix+"\n"+String(report.amount(amount))
            } else {
            let rows=report.contributions[amount] ?? []
            let start=(request.page-1)*20
            guard rows.indices.contains(start) || (rows.isEmpty && start==0) else { throw FinanceError.invalid }
            let entries=rows.dropFirst(start).prefix(20).map { "\($0.day) · \($0.amount)\n流水 \($0.id)\n操作 \($0.operation)" }
            result=prefix+" · 第 \(request.page) 页\n"+(entries.isEmpty ? "没有非零分录" : entries.joined(separator:"\n"))
            }
        } else { throw FinanceError.invalid }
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
    @State private var metric=ProtectedMonthQuestion.Metric.expense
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
                ForEach(ProtectedMonthQuestion.Metric.allCases,id:\.self) { Text($0.rawValue).tag($0) }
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
