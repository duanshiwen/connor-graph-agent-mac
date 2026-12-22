#if FINANCE_ISOLATED_TESTS
import SwiftUI

// Synthetic harness only. A protected native host supplies an already scoped preview.
struct ExplanationReview: View {
    let service: FinanceService
    let preview: FinanceService.ExplanationPreview
    @Environment(\.scenePhase) private var phase
    @State private var running: Task<Void, Never>?
    @State private var finished = false
    @State private var receipt: FinanceService.AnswerReceipt?
    @State private var dismissed = false

    private func cancel() {
        dismissed = true
        receipt = nil
        running?.cancel()
        running = nil
        Task { await service.cancelExplanation(preview) }
    }

    var body: some View {
        Group {
            if dismissed || phase != .active {
                Text("已关闭私密预览")
            } else {
                List {
                    Section("仅本次发送 · 金额为最小货币单位") {
                        LabeledContent("目标", value: preview.provider)
                        LabeledContent("用途", value: preview.purpose)
                        ForEach(preview.fields.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: preview.fields[key] ?? "")
                        }
                    }
                    if let receipt {AnswerEvidenceView(service:service,receipt:receipt,onInvalid:{self.receipt=nil})}
                    if !finished {
                        Button("确认仅发送以上字段") {
                            finished = true
                            running = Task {
                                _ = try? await service.confirmExplanationFromNativeView(preview)
                                guard !Task.isCancelled, !dismissed, phase == .active,
                                      (try? service.session.authorized { true }) == true else { return }
                                receipt = await service.currentAnswerReceipt()
                            }
                        }.frame(minHeight: 48)
                    }
                    Button("关闭并清除", role: .cancel) { cancel() }.frame(minHeight: 48)
                }
            }
        }
        .privacySensitive()
        .onDisappear { cancel() }
        .onChange(of: phase) { if phase != .active { cancel() } }
    }
}
#endif
