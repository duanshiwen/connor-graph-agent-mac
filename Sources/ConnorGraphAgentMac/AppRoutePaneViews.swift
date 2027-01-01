import SwiftUI
import ConnorGraphAppSupport

struct CraftListPaneView: View {
    let graph: AppFeatureGraph
    @Binding var selection: SidebarItem?

    var body: some View {
        listRouteView(selection ?? .agentChat)
    }

    private var openPeerChat: (Int64) -> Void {
        { peerId in
            guard let im = graph.im else { return }
            Task { await im.openPeerConversation(peerId: peerId) }
            _ = graph.shell.select(.agentChat)
        }
    }

    private func listRouteView(_ route: SidebarItem) -> some View {
        Group {
            switch route {
            case .agentChat:
                ChatListRouteView(
                    model: graph.chat,
                    governanceModel: graph.governance,
                    sessionActions: graph.chatActions.session,
                    rowActions: graph.chatSessionListActions,
                    imModel: graph.im,
                    onAddFriend: { graph.shell.requestAddFriend() }
                )
            case .llmSettings:
                CraftSettingsListPane(shellModel: graph.shell, selection: $selection)
            case .calendar:
                CraftCalendarListPane(model: graph.calendar, forwarding: makeListItemForwarding(graph: graph))
            case .contacts:
                CraftContactsListPane(
                    model: graph.contacts,
                    im: graph.im,
                    onOpenPeerChat: openPeerChat,
                    forwarding: makeListItemForwarding(graph: graph)
                )
            case .rss:
                RSSListRouteView(model: graph.rss, forwarding: makeListItemForwarding(graph: graph))
            case .interactiveWeb:
                InteractiveWebListRouteView(model: graph.interactiveWeb)
            case .miniApps:
                MiniAppListRouteView(model: graph.miniApps)
            case .ledger:
                if let model = graph.ledger { AccountLedgerListView(model: model, onBack: { _ = graph.shell.select(.agentChat) }) }
                else { Text(graph.errors.message ?? "财务正在准备中…") }
            case .mail:
                MailListRouteView(model: graph.mail, forwarding: makeListItemForwarding(graph: graph))
            case .knowledgeMarketplace:
                CloudKnowledgeMarketplaceListPane(
                    store: graph.knowledgeMarketplace,
                    creatorStore: graph.knowledgeCreator,
                    sessions: graph.chat.sessions.allSessions,
                    sessionActions: graph.chatActions.session
                )
            case .automation, .scheduledTasks:
                CraftTaskAutomationListPane(
                    model: graph.tasks,
                    governanceConfig: graph.governance.config,
                    kind: .scheduled
                )
            case .eventTriggeredTasks:
                CraftTaskAutomationListPane(
                    model: graph.tasks,
                    governanceConfig: graph.governance.config,
                    kind: .eventTriggered
                )
            default:
                CraftSimpleListPane(title: route.rawValue, subtitle: "康纳同学工作区", rows: [])
            }
        }
        .background {
            AppRouteActivationSentinel(
                route: route,
                pane: .list,
                tracker: graph.shell.routePerformanceTracker
            )
        }
    }
}

struct CraftDetailPaneView: View {
    let graph: AppFeatureGraph
    @ObservedObject var identityStore: AppUserIdentityStore
    var selection: SidebarItem
    var compactLedger = false

    var body: some View {
        detailRouteView(selection)
    }

    private var openPeerChat: (Int64) -> Void {
        { peerId in
            guard let im = graph.im else { return }
            Task { await im.openPeerConversation(peerId: peerId) }
            _ = graph.shell.select(.agentChat)
        }
    }

    private func detailRouteView(_ route: SidebarItem) -> some View {
        Group {
            switch route {
            case .entities:
                GraphEntitiesView(
                    entities: graph.graphDiagnostics.entities,
                    statements: graph.graphDiagnostics.statements,
                    episodes: graph.graphDiagnostics.episodes
                )
            case .search:
                SearchView(model: graph.graphDiagnostics)
            case .observeLog:
                ObserveLogView(entries: graph.graphDiagnostics.observeLogEntries)
            case .agentChat:
                if let im = graph.im, im.selectedConversationId != nil {
                    ImChatDetailView(model: im)
                } else {
                    ChatDetailRouteView(model: graph.chat, chatActions: graph.chatActions, imModel: graph.im)
                        .environment(graph.ledger)
                }
            case .promotionQueue:
                PromotionQueueView(model: graph.graphDiagnostics)
            case .pendingApprovals:
                AgentPendingApprovalReviewView(model: graph.chat, chatActions: graph.chatActions)
            case .automation, .scheduledTasks:
                TaskAutomationDetailPane(model: graph.tasks, kind: .scheduled)
            case .eventTriggeredTasks:
                TaskAutomationDetailPane(model: graph.tasks, kind: .eventTriggered)
            case .calendar:
                CalendarSourceSettingsView(model: graph.calendar)
            case .contacts:
                ContactsSourceSettingsView(
                    model: graph.contacts,
                    im: graph.im,
                    onOpenPeerChat: openPeerChat
                )
            case .mail:
                MailDetailRouteView(model: graph.mail)
            case .rss:
                RSSDetailRouteView(model: graph.rss)
            case .interactiveWeb:
                InteractiveWebDetailRouteView(model: graph.interactiveWeb, forwarding: makeListItemForwarding(graph: graph))
            case .miniApps:
                MiniAppDetailRouteView(model: graph.miniApps) { id, editing in
                    graph.chatActions.session.newChatSession()
                    graph.chatActions.composer.updateSelectedChatInputDraft("请调用 base.guide，appID 为 \(id)，mode 为 \(editing ? "authoring" : "usage")，然后\(editing ? "帮我修改" : "使用")这个小程序。")
                    _ = graph.shell.select(.agentChat)
                }
            case .ledger:
                if let model = graph.ledger { AccountLedgerDetailView(model:model,voice:SessionSpeechTranscriptionController(),yellow:ConnorCraftPalette.brandYellow,surface:ConnorCraftPalette.surface,onAccent:ConnorCraftPalette.onAccent,onExit:compactLedger ? { _ = graph.shell.select(.agentChat) } : nil).tint(ConnorCraftPalette.accent).background(ConnorCraftPalette.background) }
                else { Text(graph.errors.message ?? "财务正在准备中…") }
            case .knowledgeMarketplace:
                CloudKnowledgeMarketplaceDetailPane(
                    store: graph.knowledgeMarketplace,
                    creatorStore: graph.knowledgeCreator,
                    sessions: graph.chat.sessions.allSessions,
                    sessionActions: graph.chatActions.session
                )
            case .llmSettings:
                ConnorSettingsDetailView(graph: graph, identityStore: identityStore)
            }
        }
        .background {
            AppRouteActivationSentinel(
                route: route,
                pane: .detail,
                tracker: graph.shell.routePerformanceTracker
            )
        }
    }
}


// MARK: - 列表项转发上下文

private enum ListItemForwardingError: LocalizedError {
    case imUnavailable

    var errorDescription: String? {
        switch self {
        case .imUnavailable: "IM 功能未就绪，暂时无法转发。"
        }
    }
}

@MainActor
private func makeListItemForwarding(graph: AppFeatureGraph) -> ListItemForwardingContext {
    let emptyPager = ForwardDestinationPager(
        sessionsLoader: { _, _ in ([], nil) },
        conversationsLoader: { _, _ in ([], nil) }
    )
    return ListItemForwardingContext(
        makePager: { graph.im?.makeForwardDestinationPager() ?? emptyPager },
        send: { bundle, keys in
            guard let im = graph.im else { throw ListItemForwardingError.imUnavailable }
            try await im.forward(bundle: bundle, destinationKeys: keys)
        }
    )
}
