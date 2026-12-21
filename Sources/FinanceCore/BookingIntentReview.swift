import SwiftUI

// A native host must already hold the independent draft grant. No chat tool is registered.
struct BookingIntentReview: View {
    let service: FinanceService
    let grant: FinanceService.BookingGrant
    let ref: String
    @Environment(\.scenePhase) private var phase
    @State private var details: FinanceService.NativeBooking?
    @State private var closed = false
    @State private var message = ""

    private func close() {
        closed = true
        details = nil
        Task { await service.cancelBookingFromNativeView(ref, grant: grant) }
    }

    var body: some View {
        Group {
            if phase != .active || closed {
                Text(message.isEmpty ? "已关闭记账草稿" : message)
            } else if let details {
                List {
                    Section("核对记账草稿 · 金额为最小货币单位") {
                        Text(details.posting.business_date)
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
                    Button("确认本机入账") {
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
            let current = try? await service.bookingForNativeView(ref, scope: service.session.scope, grant: grant)
            guard !Task.isCancelled, !closed, phase == .active, let current else { close(); return }
            details = current
        }
        .onChange(of: phase) { if phase != .active { close() } }
        .onDisappear { close() }
    }
}
