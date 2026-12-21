#if FINANCE_ISOLATED_TESTS && canImport(SwiftUI)
import SwiftUI

struct EntityReviewPage: View {
    let service: FinanceService
    let access: ImportSendAccess
    @State private var view: EntityStream?
    @State private var preview: FinanceService.EntityPreview?
    @State private var status = ""
    @State private var busy = false
    @State private var generation = 0

    private func perform(_ operation: String? = nil, ticket: String? = nil) async {
        guard !busy else { return }
        let token = generation
        busy = true
        defer { busy = false }
        preview = nil
        do {
            if let ticket { _ = try await service.confirmEntity(ticket, access: access) }
            if let operation {
                let result = try await service.prepareEntityChoice(operation, access: access)
                guard token == generation else { return }
                preview = result
                status = "请核对下列全部变动。确认后仅写入隔离待发区。"
            } else {
                let result = try await service.inspectEntities(access)
                guard token == generation else { return }
                view = result
                status = ticket == nil ? "" : "选择已保存，未覆盖当前账本。"
            }
        } catch {
            view = nil
            status = "授权失效或版本变化，请重新核对。"
        }
    }

    var body: some View {
        List {
            Text("独立核对，不修改当前账本。")
            if !status.isEmpty { Text(status) }
            if let preview {
                ForEach(preview.after.values.keys.sorted(), id: \.self) { id in
                    if let item = preview.after.values[id], item != preview.before.values[id] {
                        Text("\(id.suffix(8)) · \(item.kind)\n\(item.value)")
                    }
                }
                Button("确认整组选择") { Task { await perform(ticket: preview.ticket) } }.frame(minHeight: 48)
                Button("取消") { Task { await perform() } }.frame(minHeight: 48)
            } else if let view {
                Text("争议 \(view.conflicts.count) 项，等待前置 \(view.waiting.count) 项")
                if let result = try? EntityLedger(view, isolatedSubtotal: true) {
                    if !result.excluded.isEmpty {
                        Text("以下仅为排除争议退款后的小计")
                        ForEach(result.excluded.keys.sorted(), id: \.self) { id in
                            Text("\(id.suffix(8)) 排除 \(result.ledger.currency.display(result.excluded[id] ?? 0))")
                        }
                    }
                    let totals = result.totals, unit = result.ledger.currency
                    Text("\(unit.rawValue) · 收入 \(unit.display(totals.income)) · 费用 \(unit.display(totals.expense))")
                    if let net = totals.netAssets { Text("净资产 \(unit.display(net))") }
                }
                ForEach(view.conflicts.sorted(), id: \.self) { id in
                    Section("对象 " + id.suffix(8)) {
                        ForEach(view.heads[id] ?? [], id: \.self) { op in
                            if let item = view.options[id]?[op] {
                                Text(item.value)
                                Button("预览选择整组 " + op.suffix(8)) { Task { await perform(op) } }.frame(minHeight: 48)
                            }
                        }
                    }
                }
            }
            Button("重新核验") { Task { await perform() } }.frame(minHeight: 48)
        }.disabled(busy).task { await perform() }.onDisappear {
            generation += 1
            preview = nil
            view = nil
            status = ""
        }
    }
}
#endif
