#if FINANCE_ISOLATED_TESTS
import SwiftUI

struct DetailInferenceView:View {
    let service:FinanceService
    let model:FinanceViewModel
    let journal:Journal
    @State private var available=false
    @State private var from=""
    @State private var until=""
    @State private var read:FinanceService.DetailReadGrant?
    @State private var candidates=[FinanceService.DetailCandidate]()
    @State private var selected=Set<String>()
    @State private var offset=0
    @State private var preview:FinanceService.DetailPreview?
    @State private var receipt:FinanceService.AnswerReceipt?
    @State private var message=""
    @State private var running=false
    @State private var generation=UUID()
    @State private var work:Task<Void,Never>?
    var body:some View {
        Group {
            if available {
                Section("明细推理 · 仅本次") {
                    Text("读取与发送分别授权。最多选择20笔，仅发送日期、币种、交易类型和最小单位金额，不发送内部标识、备注、商户或附件。")
                    TextField("起始日期 YYYY-MM-DD",text:$from).frame(minHeight:48).disabled(running)
                    TextField("截止日期 YYYY-MM-DD",text:$until).frame(minHeight:48).disabled(running)
                    if read==nil {
                        Button("授权本次读取候选流水") {load()}.frame(minHeight:48).disabled(running)
                    } else {
                        Text("已选择 \(selected.count) / 20 笔")
                        ForEach(candidates) {item in
                            Toggle(isOn:Binding(get:{selected.contains(item.id)},set:{on in
                                if let preview {Task {await service.cancelDetailPreview(preview)}}
                                preview=nil;receipt=nil
                                if on {if selected.count<20 {selected.insert(item.id)}} else {selected.remove(item.id)}
                            })) {Text(item.row.date+" · "+item.row.currency+" · "+item.row.type+" · "+item.row.amount)}.frame(minHeight:48).disabled(running)
                        }
                        HStack {
                            Button("上一页") {page(max(0,offset-50))}.frame(minHeight:48).disabled(offset==0)
                            Button("下一页") {page(offset+50)}.frame(minHeight:48).disabled(candidates.count<50)
                        }.frame(minHeight:48).disabled(running)
                        if let preview {
                            Text("提供方 "+preview.provider)
                            Text(preview.purpose+" · "+preview.from+" 至 "+preview.until)
                            Text("字段 "+preview.fields.joined(separator:"、"))
                            ForEach(preview.rows.indices,id:\.self) {index in
                                let row=preview.rows[index]
                                Text(row.date+" · "+row.currency+" · "+row.type+" · "+row.amount)
                                Text("CNFA0001 · "+row.facts.map{$0.ref+" / "+$0.field+" / "+$0.currency+" / "+$0.amount_minor}.joined(separator:"，"))
                            }
                            Button("确认仅发送以上字段") {confirm(preview)}.frame(minHeight:48).disabled(running)
                        } else {
                            Button("单独授权发送并预览") {prepare()}.disabled(selected.isEmpty || running).frame(minHeight:48)
                        }
                    }
                    Button("取消并清除本次内容") {clear()}.frame(minHeight:48)
                    if !message.isEmpty {Text(message)}
                    if let receipt {AnswerEvidenceView(service:service,receipt:receipt,onInvalid:{self.receipt=nil})}
                }
            }
        }
        .task {
            from=journal.ledger.transactions.map(\.business_date).min() ?? ""
            until=journal.ledger.transactions.map(\.business_date).max() ?? ""
            available=await service.canExplainDetails()
        }
        .onChange(of:[from,until]) {_,_ in clear()}
        .onChange(of:journal.history.count) {_,_ in clear()}
        .onChange(of:model.entityAccess.map{ObjectIdentifier($0)}) {_,_ in clear()}
        .onDisappear {clear()}
        .privacySensitive()
    }
    private func valid(_ ticket:UUID)->Bool {ticket==generation && !model.hidden && !model.locked && !Task.isCancelled}
    private func run(_ action:@escaping @MainActor (UUID) async throws -> Void) {
        work?.cancel();generation=UUID();let ticket=generation
        running=true;message="";receipt=nil
        work=Task { @MainActor in
            do {try await action(ticket)} catch {if valid(ticket){message="本次读取或发送未完成，请检查授权并重新选择。"}}
            if ticket==generation {running=false}
        }
    }
    private func clear() {
        generation=UUID();work?.cancel();work=nil;running=false
        if let read {Task {await service.cancelDetailRead(read)}}
        read=nil;preview=nil;candidates=[];selected=[];receipt=nil;message="";offset=0
    }
    private func load() {
        run {ticket in
            let grant=try await service.authorizeDetailReadFromNativeView(access:model.entityAccess)
            guard valid(ticket) else {await service.cancelDetailRead(grant);return}
            read=grant
            let rows=try await service.detailCandidates(grant,from:from,until:until)
            guard valid(ticket) else {await service.cancelDetailRead(grant);return}
            candidates=rows;offset=0
        }
    }
    private func page(_ next:Int) {
        guard let read else{return}
        run {ticket in
            let rows=try await service.detailCandidates(read,from:from,until:until,offset:next)
            guard valid(ticket) else{return}
            candidates=rows;offset=next;preview=nil
        }
    }
    private func prepare() {
        guard let read else{return}
        let ids=selected.sorted()
        run {ticket in
            let send=try await service.authorizeDetailSendFromNativeView(read)
            let draft=try await service.previewDetailInference(send,from:from,until:until,selected:ids)
            guard valid(ticket),selected==Set(ids) else {await service.cancelDetailInference(draft);return}
            preview=draft
        }
    }
    private func confirm(_ preview:FinanceService.DetailPreview) {
        run {ticket in
            _ = try await service.confirmDetailInferenceFromNativeView(preview)
            guard valid(ticket) else{return}
            self.preview=nil;read=nil;candidates=[];selected=[];receipt=await service.currentAnswerReceipt()
        }
    }
}
#endif