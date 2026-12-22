import SwiftUI

struct SyncCenter: View {
    let service: FinanceService
    let book: String
    var model:FinanceViewModel? = nil
    @State private var report: FinanceService.SyncProgress?
    @State private var failed = false
    @State private var refresh = 0

    var body: some View {
        List {
            #if FINANCE_ISOLATED_TESTS
            if let model,model.syncPipeline != nil {
                Section("隔离同步授权") {
                    Toggle("允许本次解锁期间自动同步",isOn:Binding(get:{model.syncScheduler != nil},set:{model.enableScheduledSync($0)}))
                    Text("前台与网络恢复时检查设备资格，再拉取、合并和上传。锁定或退出后需要重新授权。")
                    Button("立即同步") {model.syncScheduler?.signal(.refresh)}.frame(minHeight:48)
                }
            }
            #endif
            Section("本机只读快照") {
                Text("真实同步已关闭。仅查看进度，不发送、重试或清除。")
                Button("重新读取本机状态") { refresh += 1 }.frame(minHeight: 48)
            }
            if let report {
                Section("当前账本") {
                    LabeledContent("待封装意图", value: String(report.pendingSeal))
                    Text("待封装意图尚未形成可发送记录。")
                    LabeledContent("已提交待回执", value: report.awaitingReceipt.map(String.init) ?? "未知")
                }
                if !report.postingCounts.isEmpty {
                    Section("单笔发送核对") {
                        LabeledContent("已封装", value: String(report.postingCounts["sealed"] ?? 0))
                        LabeledContent("待查回执", value: String(report.postingCounts["attempted"] ?? 0))
                        LabeledContent("待追拉核对", value: String(report.postingCounts["receipt"] ?? 0))
                        LabeledContent("已核实", value: String(report.postingCounts["verified"] ?? 0))
                        LabeledContent("冲突", value: String(report.postingCounts["conflict"] ?? 0))
                    }
                }
                Section("账号收件库") {
                    if let status = report.account {
                        LabeledContent("已接收游标", value: String(status.received))
                        LabeledContent("本轮最高游标", value: String(status.highWater))
                        LabeledContent("连续处理至", value: String(status.processed))
                        LabeledContent("未下载", value: String(status.missing))
                        Text("冲突和暂存块计入连续处理进度，未计入已应用。")
                        counts(status)
                    } else { Text("账号收件库不可用。") }
                }
            } else if failed {
                Text("无法核验同步进度。")
            } else { ProgressView() }
        }
        .task(id: refresh) {
            failed = false
            report = nil
            let value = try? await service.syncProgress(scope: service.session.scope, book: book)
            guard !Task.isCancelled, (try? service.session.authorized { true }) == true else { return }
            report = value
            failed = value == nil
        }
        .onDisappear { report = nil }
        .privacySensitive()
    }

    @ViewBuilder private func counts(_ status: FinanceInbox.Progress) -> some View {
        LabeledContent("未处理", value: String(status.counts[.received, default: 0]))
        LabeledContent("等待密钥", value: String(status.counts[.missingKey, default: 0]))
        LabeledContent("缺依赖", value: String(status.counts[.missingDependencies, default: 0]))
        LabeledContent("已隔离", value: String(status.counts[.quarantined, default: 0]))
        LabeledContent("需要升级", value: String(status.counts[.requiresUpgrade, default: 0]))
        LabeledContent("已暂存块", value: String(status.counts[.stagedBlock, default: 0]))
        LabeledContent("已应用", value: String(status.counts[.applied, default: 0]))
        LabeledContent("冲突待裁决", value: String(status.counts[.conflict, default: 0]))
    }
}
