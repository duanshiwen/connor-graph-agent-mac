#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI) && canImport(Security)
import SwiftUI

@MainActor
struct SourceReviewPage: View {
    let model: FinanceViewModel
    let service: FinanceService
    @State private var audit: ImportSourceReview.Audit?
    @State private var ticket: ImportSourceReview.Ticket?
    @State private var busy = false
    @State private var closed = false
    @State private var failed = false

    private var live: Bool { !closed && !model.hidden && !model.locked && !Task.isCancelled }

    private func review(_ group: ImportSourceReview.Group? = nil, selected: String? = nil,
                        approving: ImportSourceReview.Ticket? = nil) async {
        guard live, !busy, let provider = model.sourceInputs else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            if let group {
                let next = try await service.previewSource(provider(), source: group.source, selected: selected)
                guard live, next.choice.candidates == group.disputed else {
                    await service.cancelSource(next)
                    throw FinanceError.stale
                }
                ticket = next
                return
            }
            if let approving {
                guard ticket == approving else { return }
                try await service.confirmSource(approving, input: provider())
                ticket = nil
            }
            let loaded = try await service.inspectSources(provider())
            if live { audit = loaded }
        } catch {
            cancel()
            audit = nil
            failed = true
        }
    }

    private func cancel() {
        if let ticket { Task { await service.cancelSource(ticket) } }
        ticket = nil
    }

    private func label(_ row: ImportSourceReview.Member) -> String {
        "\(row.day) · \(row.funding) → \(row.expense) · \(model.money(row.amount))"
    }

    var body: some View {
        List {
            Text("选择只影响复核合计，不更改已入账流水。")
            if failed { Text("无法核实最新状态，请重新读取后核对。") }
            if let ticket {
                Text("复核合计 \(model.money(ticket.before)) → \(model.money(ticket.after))")
                if let row = ticket.choice.candidates.first(where: { $0.operation == ticket.choice.selected }) {
                    Text(label(row))
                } else { Text("撤回本次选择，恢复为待复核。") }
                Button("确认本次变更") { Task { await review(approving: ticket) } }
                Button("取消") { cancel() }
            } else {
                Button("重新读取") { Task { await review() } }
                if let audit {
                    Text("复核合计 \(model.money(audit.total)) · 已记录 \(audit.history.count) 次变更")
                    let conflicts = audit.review.groups.filter { !$0.disputed.isEmpty }
                    if conflicts.isEmpty { Text("没有待核对的同源争议。") }
                    ForEach(conflicts, id: \.source) { group in
                        Section("来源 \(group.source.prefix(10))") {
                            ForEach(group.disputed, id: \.operation) { row in
                                if audit.applied[group.source] == row.operation {
                                    Text("已选 · " + label(row))
                                    Button("预览撤回") { Task { await review(group) } }
                                } else {
                                    Button(label(row)) { Task { await review(group, selected: row.operation) } }
                                }
                            }
                        }
                    }
                }
            }
        }
        .disabled(busy).privacySensitive()
        .task { closed = false; await review() }
        .onDisappear { closed = true; audit = nil; cancel() }
    }
}
#endif
