import SwiftUI

struct BookingLines: View {
    @Bindable var model: FinanceViewModel
    let available: [String: AccountKind]

    var body: some View {
        let fee = model.form.kind == .transfer || model.form.kind == .repayment
        let choices = available.filter { fee ? $0.value == .expense : model.form.accepts($0.value, primary: false) }
        ForEach($model.form.extra) { $line in
            Section(fee ? "利息或费用" : "拆分明细") {
                Picker("分类", selection: $line.account) {
                    Text("请选择").tag("")
                    ForEach(choices.keys.sorted(), id: \.self) { Text($0).tag($0) }
                }
                TextField("金额", text: $line.amount)
                Button("移除此行") {
                    let id = line.id
                    model.form.extra.removeAll { $0.id == id }
                }.frame(minHeight: 48)
            }
        }
        Button(fee ? "添加利息或费用" : "添加拆分明细") {
            model.form.extra.append(.init())
        }.disabled(model.form.extra.count >= 99).frame(minHeight: 48)
    }
}
