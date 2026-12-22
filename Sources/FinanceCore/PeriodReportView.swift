#if FINANCE_ISOLATED_TESTS
import SwiftUI
import UniformTypeIdentifiers
struct PeriodReportView:View {
    let service:FinanceService
    let journal:Journal
    let access:ImportSendAccess?
    @State private var kind=PeriodReport.Kind.month
    @State private var anchor=""
    @State private var synced=false
    @State private var ticket:FinanceService.PeriodTicket?
    @State private var csv:FinanceService.PeriodCSV?
    @State private var columns=Set(PeriodReport.Column.allCases.filter{$0 != .range})
    @State private var maskDates=true
    @State private var maskAmounts=false
    @State private var busy=false
    @State private var message=""
    @State private var contribution=""
    @State private var generation=UUID()
    @State private var work:Task<Void,Never>?
    @State private var picking=false
    @State private var offset=0
    var body:some View {
        Section("周 / 月 / 年 · 账面期间报告") {
            Picker("完整自然周期",selection:$kind){Text("周一开始的完整周").tag(PeriodReport.Kind.week);Text("完整月").tag(PeriodReport.Kind.month);Text("完整年").tag(PeriodReport.Kind.year)}.disabled(busy)
            TextField("周期内日期 YYYY-MM-DD",text:$anchor).frame(minHeight:48).disabled(busy)
            if access != nil {Toggle("使用当前核验同步及本机记录",isOn:$synced).frame(minHeight:48).disabled(busy)}
            Button("读取本期与前完整期报告") {load()}.frame(minHeight:48).disabled(busy)
            if let ticket {
                Text(ticket.source+" · "+ticket.report.currency+" · "+ticket.report.timezone)
                Text("本期 "+ticket.report.bounds.from+"（含）至 "+ticket.report.bounds.until+"（不含）")
                Text("对照 "+ticket.report.bounds.previousFrom+"（含）至 "+ticket.report.bounds.previousUntil+"（不含），不是月中同比。")
                Text("按业务日期和当前生效交易；期初/期末为账面净资产。现金变化排除期初/权益调整；未加入行情估值或汇率。金额为最小货币单位。")
                Text(ticket.report.coverage)
                if !ticket.report.current.missingOpenings.isEmpty {
                    Text("有账户缺少已核期初：净资产未知，仅已知小计。期初 "+String(ticket.report.knownOpening)+"，期末 "+String(ticket.report.current.knownAssets))
                }
                ForEach(ticket.report.metrics,id:\.self){metric in
                    Text(metric+" · 本期 "+value(ticket.report.amount(metric,prior:false))+" · 前期 "+value(ticket.report.amount(metric,prior:true))+" · 差额 "+value(try? ticket.report.difference(metric)))
                }
                DisclosureGroup("分类净消费 · 当前同版本依据") {
                    ForEach(ticket.report.current.categories.keys.sorted(),id:\.self){code in Text(code+" · "+String(ticket.report.current.categories[code] ?? 0))}
                }
                DisclosureGroup("本期贡献流水") {
                    ForEach(Array(ticket.report.rows.indices.dropFirst(offset).prefix(50)),id:\.self){index in
                        Button(ticket.report.rows[index].business_date+" · 查看第"+String(index+1)+"笔贡献") {
                            let token=generation;work?.cancel();busy=true
                            work=Task { @MainActor in
                                do {
                                    let detail=try await service.periodContribution(ticket,index:index)
                                    guard !Task.isCancelled,generation==token,self.ticket === ticket else{return};contribution=detail
                                } catch {if !Task.isCancelled,generation==token,self.ticket === ticket {clear();message="资料源已变，请重新读取。"}}
                                if generation==token {busy=false}
                            }
                        }.frame(minHeight:48)
                    }
                    HStack {
                        Button("上一页"){offset=max(0,offset-50);contribution=""}.frame(minHeight:48).disabled(offset==0)
                        Button("下一页"){offset+=50;contribution=""}.frame(minHeight:48).disabled(offset+50>=ticket.report.rows.count)
                    }
                    if !contribution.isEmpty {Text(contribution).textSelection(.disabled)}
                }
                DisclosureGroup("导出此snapshot汇总 CSV") {
                    Text("范围固定为上方本期/前期，不能另改日期。CSV未加密，其他有文件权限的应用可能读取。金额为最小货币单位（CNY等为分、JPY为元）。")
                    ForEach(PeriodReport.Column.allCases,id:\.self){column in
                        Toggle(column.rawValue,isOn:Binding(get:{columns.contains(column)},set:{on in csv=nil;if on {columns.insert(column)} else {columns.remove(column)}})).frame(minHeight:48).disabled(busy || csv != nil)
                    }
                    Toggle("遮盖范围日期",isOn:$maskDates).frame(minHeight:48).disabled(busy || csv != nil)
                    Toggle("遮盖金额",isOn:$maskAmounts).frame(minHeight:48).disabled(busy || csv != nil)
                    if let csv {
                        Text("金额为最小货币单位（CNY等为分、JPY为元）。仅导出 "+csv.columns.map(\.rawValue).sorted().joined(separator:"、")+"；日期 "+(csv.maskDates ? "***":"明文")+"，金额 "+(csv.maskAmounts ? "***":"明文")+"。")
                        #if os(macOS)
                        Button("确认CSV未加密并选择保存位置") {
                            work=Task { @MainActor in if let target=await CSVSaveTarget.choose(){await save(csv,target:target)} }
                        }.frame(minHeight:48).disabled(busy)
                        #else
                        Button("确认CSV未加密并选择保存文件夹"){picking=true}.frame(minHeight:48).disabled(busy)
                        #endif
                    } else {
                        Button("预览所选列与脱敏方式") {
                            let token=generation;let selected=columns;let dates=maskDates;let amounts=maskAmounts;work?.cancel();busy=true
                            work=Task { @MainActor in
                                do {
                                    let result=try await service.previewPeriodCSV(ticket,columns:selected,maskDates:dates,maskAmounts:amounts)
                                    guard !Task.isCancelled,generation==token,self.ticket === ticket else{return};csv=result
                                } catch {if !Task.isCancelled,generation==token,self.ticket === ticket {message="导出未获许可或资料源已变。"}}
                                if generation==token {busy=false}
                            }
                        }.frame(minHeight:48).disabled(busy || columns.isEmpty)
                    }
                }
            }
            Button("取消并清除期间报告"){clear()}.frame(minHeight:48)
            if !message.isEmpty {Text(message)}
        }
        .onChange(of:anchor){_,_ in clear()}.onChange(of:kind){_,_ in clear()}.onChange(of:synced){_,_ in clear()}
        .onChange(of:journal.history.count){_,_ in clear()}.onChange(of:access.map{ObjectIdentifier($0)}){_,_ in clear()}
        .onDisappear {clear()}
        .task(id:ticket.map{ObjectIdentifier($0)}) {
            guard let expected=ticket else {return}
            while !Task.isCancelled {
                let valid=await service.periodCurrent(expected)
                if Task.isCancelled{return}
                if !valid {if ticket === expected {clear();message="资料源或权限已变，请重新读取。"};return}
                try? await Task.sleep(for:.milliseconds(250))
            }
        }
        .privacySensitive()
        #if !os(macOS)
        .fileImporter(isPresented:$picking,allowedContentTypes:[.folder],allowsMultipleSelection:false){result in
            guard case let .success(urls)=result,urls.count==1,let csv else {return}
            work=Task { @MainActor in await save(csv,target:.pickedFolder(urls[0])) }
        }
        #endif
    }
    private func value(_ value:Int64?)->String {value.map(String.init) ?? "未知"}
    private func clear(){generation=UUID();work?.cancel();work=nil;busy=false;offset=0;contribution="";message="";csv=nil
        if let ticket {Task {await service.cancelPeriodReport(ticket)}};ticket=nil}
    private func load(){clear();let token=generation;busy=true
        work=Task { @MainActor in
            do {
                let result=try await service.preparePeriodReport(kind:kind,anchor:anchor,access:synced ? access:nil)
                guard !Task.isCancelled,generation==token else {await service.cancelPeriodReport(result);return};ticket=result
            } catch {if generation==token {message="请检查周期日期、资料源完整性和权限。"}}
            if generation==token {busy=false}
        }
    }
    private func save(_ selected:FinanceService.PeriodCSV,target:CSVSaveTarget)async {
        guard csv === selected else{return};busy=true
        do {try await service.confirmPeriodCSV(selected,target:target);if csv === selected {csv=nil;message="期间汇总CSV已保存。"}}
        catch {if csv === selected {csv=nil;message="未导出，请重新读取报告和授权。"}}
        busy=false
    }
}
#endif
