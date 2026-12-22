import SwiftUI
import AppKit
import ConnorGraphCore
import ConnorGraphAppSupport

struct AutomationRuntimePanelView: View {
    @Bindable var model: TaskAutomationFeatureModel

    private var presentation: TaskManagementUIPresentation {
        model.presentation
    }

    var body: some View {
        RuntimePanelScaffold(
            title: "任务与自动化",
            subtitle: "系统任务、用户任务和 AI 任务按时间或周期运行，新建会话并发送消息。",
            metrics: [
                ("总计", "\(presentation.summary.totalTaskCount)"),
                ("系统", "\(presentation.summary.systemTaskCount)"),
                ("用户", "\(presentation.summary.userTaskCount)"),
                ("AI", "\(presentation.summary.aiTaskCount)"),
                ("定时", "\(presentation.summary.scheduledTaskCount)"),
            ],
            onRefresh: {
                model.reload()
            }
        ) {
            if model.isRunningScheduledTasks {
                Label("正在执行到期任务…", systemImage: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            SectionHeader(title: "定时任务")
            if presentation.scheduledTasks.isEmpty {
                Text("暂无定时任务。系统任务会在启动时自动补齐。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(presentation.scheduledTasks) { card in
                TaskRuntimeCard(card: card, model: model)
            }
        }
        .onAppear {
            model.reload()
        }
    }
}

private struct TaskRuntimeCard: View {
    var card: TaskManagementUICard
    @Bindable var model: TaskAutomationFeatureModel

    var body: some View {
        RuntimePanelCard(
            title: card.title,
            subtitle: card.originBadge,
            detail: detail,
            chips: chips,
            severity: card.severity
        )
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 8) {
                if card.canStop {
                    TaskRuntimeCardActionButton(title: "暂停", systemImage: "pause.fill") {
                        model.stopTask(card.id)
                    }
                }
                if card.canRestore {
                    TaskRuntimeCardActionButton(title: "恢复", systemImage: "play.fill") {
                        model.restoreTask(card.id)
                    }
                }
                if card.canDelete {
                    TaskRuntimeCardActionButton(title: "删除", systemImage: "trash", role: .destructive) {
                        model.deleteTask(card.id)
                    }
                }
            }
            .padding(12)
        }
    }

    private var detail: String {
        [
            card.targetLabel.isEmpty ? nil : "目标：\(card.targetLabel)",
            card.nextRunLabel.isEmpty ? nil : "下次：\(card.nextRunLabel)",
            card.lastRunLabel.isEmpty ? nil : "上次：\(card.lastRunLabel)",
            card.lastErrorLabel.isEmpty ? nil : "错误：\(card.lastErrorLabel)",
            card.rationaleLabel.isEmpty ? nil : "原因：\(card.rationaleLabel)"
        ].compactMap { $0 }.joined(separator: "\n")
    }

    private var chips: [String] {
        var values = [card.triggerLabel, card.statusLabel]
        if !card.deleteDisabledReason.isEmptyOrNil { values.append(card.deleteDisabledReason ?? "") }
        return values
    }
}

private struct TaskRuntimeCardActionButton: View {
    var title: String
    var systemImage: String
    var role: ButtonRole?
    var action: () -> Void

    init(title: String, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption2.weight(.semibold))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(ConnorSecondaryButtonStyle())
        .controlSize(AppButtonLayout.controlSize)
        .help(title)
    }
}

private extension Optional where Wrapped == String {
    var isEmptyOrNil: Bool { self?.isEmpty ?? true }
}

private struct RuntimePanelScaffold<Content: View>: View {
    var title: String
    var subtitle: String
    var metrics: [(String, String)]
    var onRefresh: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title)
                            .font(AppTypography.pageTitle)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("刷新", action: onRefresh)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 10)], spacing: 10) {
                    ForEach(metrics, id: \.0) { metric in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(metric.0).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Text(metric.1).font(.title2.weight(.semibold))
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    content
                }
            }
            .padding(20)
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.18))
    }
}

private struct SectionHeader: View {
    var title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .padding(.top, 8)
    }
}

private struct RuntimePanelCard: View {
    var title: String
    var subtitle: String
    var detail: String
    var chips: [String]
    var severity: AgentEventPresentationSeverity

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Circle().fill(color(for: severity)).frame(width: 8, height: 8)
                Text(title).font(.headline)
                Spacer()
                Text(subtitle).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if !detail.isEmpty {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            if !chips.isEmpty {
                PanelChips(values: Array(chips.prefix(8)))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct PanelChips: View {
    var values: [String]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(values, id: \.self) { value in
                Text(value)
                    .font(.caption2)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary.opacity(0.24), in: Capsule())
            }
        }
    }
}

private func color(for severity: AgentEventPresentationSeverity) -> Color {
    switch severity {
    case .info: .blue
    case .success: .green
    case .warning: .orange
    case .error: .red
    }
}
