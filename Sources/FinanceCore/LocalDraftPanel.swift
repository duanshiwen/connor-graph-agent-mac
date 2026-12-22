#if canImport(SwiftUI) && canImport(Security)
import SwiftUI

extension LocalDraft {
    static let kinds: [(key: String, value: Booking.Kind)] = [
        ("expense", .expense), ("income", .income), ("transfer", .transfer),
        ("repayment", .repayment), ("refund", .refund)
    ]

    static func capture(_ booking: Booking) throws -> Self {
        guard booking.correction == nil, booking.interest.isEmpty, booking.interestCategory.isEmpty,
              let kind = kinds.first(where: { $0.value == booking.kind })?.key else { throw FinanceError.invalid }
        let pairs = [(booking.counterparty, booking.amount)] + booking.extra.map { ($0.account, $0.amount) }
        guard pairs.allSatisfy({ pair in
            !pair.0.contains(where: { $0.isWhitespace || $0 == "," || $0 == ";" }) &&
            !pair.1.contains(where: { $0.isWhitespace || $0 == "," || $0 == ";" })
        }) else { throw FinanceError.invalid }
        let text = pairs.map { $0.0 + " " + $0.1 }.joined(separator: ", ")
        return Self(kind: kind, day: booking.date, funding: booking.account, lines: text, original: booking.original)
    }

    func booking() throws -> Booking {
        try validate()
        guard let type = Self.kinds.first(where: { $0.key == kind })?.value else { throw FinanceError.invalid }
        let rows = lines.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == ";" })
        guard rows.count <= 100 else { throw FinanceError.invalid }
        let parsed = try rows.enumerated().map { index, row -> Booking.Extra in
            let raw = index > 0 && row.first == " " ? row.dropFirst() : row
            let fields = raw.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
            let amount = fields.count == 2 ? String(fields[1]) : ""
            guard !amount.contains(where: \.isWhitespace) else { throw FinanceError.invalid }
            return Booking.Extra(account: String(fields[0]), amount: amount)
        }
        guard let first = parsed.first else { throw FinanceError.invalid }
        return Booking(kind: type, account: funding, counterparty: first.account, amount: first.amount, date: day,
                       original: original, extra: Array(parsed.dropFirst()))
    }
}

struct LocalDraftPanel: View {
    @Bindable var model: FinanceViewModel
    @State private var discard = false
    @State private var replace = false

    var body: some View {
        Section("本机草稿") {
            Text("仅保存类型、日期、资金账户、拆分行和原消费。商户、备注、支付渠道和标签不会保存。")
            if model.localDraftVersion != nil {
                Text("入账后草稿仍保留。请核对已有流水，避免重复入账。")
            }
            if let draft = Binding($model.draftText) {
                Picker("草稿类型", selection: draft.kind) {
                    Text("未选择").tag("")
                    ForEach(LocalDraft.kinds, id: \.key) { pair in Text(pair.value.rawValue).tag(pair.key) }
                }
                TextField("日期", text: draft.day)
                TextField("资金账户", text: draft.funding)
                TextField("拆分行，例如 food 38.00, shopping 20.00", text: draft.lines)
                TextField("原消费", text: draft.original)
                Button { model.fillDraft() } label: { Text("回填新增表单").frame(minHeight: 48) }
                Button { model.draftText = nil } label: { Text("取消编辑").frame(minHeight: 48) }
            } else {
                Button { Task { await model.loadDraft() } } label: {
                    Text("继续本机草稿").frame(minHeight: 48)
                }
            }
            Button {
                if model.localDraftVersion == nil { Task { await model.saveDraft() } }
                else { replace = true }
            } label: { Text("保存本机草稿").frame(minHeight: 48) }
                .confirmationDialog("更新已保存的本机草稿？", isPresented: $replace) {
                    Button("确认更新") { Task { await model.saveDraft() } }
                    Button("取消", role: .cancel) {}
                }
            if let version = model.localDraftVersion {
                Button(role: .destructive) { discard = true } label: {
                    Text("放弃本机草稿").frame(minHeight: 48)
                }.confirmationDialog("仅删除本机这份草稿，已入账流水保持不变。", isPresented: $discard) {
                    Button("确认放弃", role: .destructive) { Task { await model.discardDraft(version) } }
                    Button("取消", role: .cancel) {}
                }
            }
        }
    }
}
#endif
