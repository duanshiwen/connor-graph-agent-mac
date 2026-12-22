#if FINANCE_ISOLATED_TESTS
import SwiftUI
struct AnswerEvidenceView:View {
    let service:FinanceService
    let receipt:FinanceService.AnswerReceipt
    let onInvalid:()->Void
    @State private var shown=true
    @State private var basis:String?
    var body:some View {
        Group {
            if shown {
                ForEach(receipt.claims.indices,id:\.self) {index in
                    Text(receipt.claims[index].text)
                    Button("查看此金额的同版本依据") {Task {
                        basis=await service.answerBasis(receipt,index:index)
                        if basis==nil {shown=false;onInvalid()}
                    }}.frame(minHeight:48)
                }
                if let basis {Text(basis).textSelection(.disabled)}
            }
        }.privacySensitive()
        .task {
            while !Task.isCancelled {
                let valid=await service.answerCurrent(receipt)
                if !valid {shown=false;basis=nil;onInvalid();return}
                try? await Task.sleep(for:.milliseconds(250))
            }
        }
        .onDisappear {basis=nil;Task {await service.cancelAnswerReceipt(receipt)}}
    }
}
#endif
