import SwiftUI

// A native host must already hold the independent draft grant. No chat tool is registered.
struct BookingIntentReview: View {
    let service: FinanceService
    let grant: FinanceService.BookingGrant
    let ref: String
    @Environment(\.scenePhase) private var phase
    @State private var plan: String?
    @State private var statement: FinanceService.StatementReview?
    @State private var details: FinanceService.NativeBooking?
    @State private var closed = false
    @State private var message = ""

    private func close() {
        closed = true
        details = nil
        statement = nil
        plan = nil
        Task { await service.cancelBookingFromNativeView(ref, grant: grant) }
    }

    var body: some View {
        Group {
            if phase != .active || closed {
                Text(message.isEmpty ? "已关闭记账草稿" : message)
            } else if let plan {
                List {
                    Text(verbatim:plan)
                    Button("确认新增计划") {
                        closed=true
                        self.plan=nil
                        Task {
                            do {
                                try await service.confirmBookingFromNativeView(ref,scope:service.session.scope,grant:grant)
                                message="已保存本机计划。"
                            } catch { message="请重新核对计划。" }
                        }
                    }.frame(minHeight:48)
                    Button("取消",role:.cancel) { close() }.frame(minHeight:48)
                }
            } else if let statement {
                List {
                    Section("核对余额 · \(statement.currency) 最小单位") {
                        LabeledContent("账户",value:statement.account)
                        LabeledContent("截止日",value:statement.through)
                        LabeledContent("账面",value:String(statement.book))
                        LabeledContent("账单",value:String(statement.reported))
                        LabeledContent("差额",value:NSDecimalNumber(decimal:statement.difference).stringValue)
                    }
                    if statement.canConfirm {
                        Button("只保存核对记录") {
                            closed = true
                            self.statement = nil
                            Task {
                                do {
                                    try await service.confirmBookingFromNativeView(ref,scope:service.session.scope,grant:grant)
                                    message = "已保存本机核对记录。"
                                } catch { message = "请重新核对。" }
                            }
                        }.frame(minHeight:48)
                    } else {
                        Text(statement.difference == 0 ? "该日已核对。" : "差额需在账户页人工核查，不会自动调整。")
                    }
                    Button("关闭",role:.cancel) { close() }.frame(minHeight:48)
                }
            } else if let details {
                List {
                    if let before = details.before, !details.reversal {
                        Section("更正前 · 金额为最小货币单位") {
                            Text(before.id)
                            Text(before.business_date)
                            if let shop=before.privateMerchant { LabeledContent("原商户",value:shop) }
                            if let note=before.note { LabeledContent("原备注",value:note) }
                            ForEach(before.entries.indices, id: \.self) { index in
                                let row = before.entries[index]
                                LabeledContent(row.account + (row.amount > 0 ? " · 借" : " · 贷"),
                                               value: details.currency.rawValue + " " + String(row.amount.magnitude))
                            }
                        }
                    }
                    Section(details.reversal ? "冲销原流水 · 金额为最小货币单位" :
                            details.before == nil ? "核对记账草稿 · 金额为最小货币单位" : "更正后 · 金额为最小货币单位") {
                        if details.reversal {
                            Text(details.posting.id)
                            Text("冲销后不计入余额和收支，保留原记录。")
                        }
                        Text(details.posting.business_date)
                        if !details.labelNames.isEmpty { LabeledContent("本机标签",value:details.labelNames.joined(separator:"、")) }
                        if let channel=details.posting.paymentChannel { LabeledContent("本机支付渠道",value:channel) }
                        if let shop=details.posting.privateMerchant { LabeledContent("本机商户",value:shop) }
                        if let note=details.posting.note { LabeledContent("备注",value:note) }
                        if let original = details.posting.original_tx_id {
                            LabeledContent("退款原流水", value: original)
                        }
                        if let channel = details.channel {
                            Text("渠道仅为输入提示，来源未经核验。")
                            Text(verbatim: channel)
                        }
                        ForEach(details.posting.entries.indices, id: \.self) { i in
                            let entry = details.posting.entries[i]
                            LabeledContent(entry.account + (entry.amount > 0 ? " · 借" : " · 贷"),
                                           value: details.currency.rawValue + " " + String(entry.amount.magnitude))
                        }
                    }
                    Button(details.reversal ? "确认本机冲销" : details.before == nil ? "确认本机入账" : "确认本机更正") {
                        closed = true
                        self.details = nil
                        Task {
                            do {
                                try await service.confirmBookingFromNativeView(ref, scope: service.session.scope, grant: grant)
                                message = "已保存到本机。"
                            } catch { message = "无法确认，请重新预览。" }
                        }
                    }.frame(minHeight: 48)
                    Button("取消", role: .cancel) { close() }.frame(minHeight: 48)
                }
            } else { ProgressView() }
        }
        .privacySensitive()
        .task {
            if let result=try? await service.planForNativeView(ref,scope:service.session.scope,grant:grant) {
                guard !Task.isCancelled,!closed,phase == .active else { close();return }
                plan=result
                return
            }
            if let result=try? await service.statementForNativeView(ref,scope:service.session.scope,grant:grant) {
                guard !Task.isCancelled,!closed,phase == .active else { close();return }
                statement=result
                return
            }
            let current = try? await service.bookingForNativeView(ref, scope: service.session.scope, grant: grant)
            guard !Task.isCancelled, !closed, phase == .active, let current else { close(); return }
            details = current
        }
        .onChange(of: phase) { if phase != .active { close() } }
        .onDisappear { close() }
    }
}
