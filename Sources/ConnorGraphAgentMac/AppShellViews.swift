import SwiftUI
import AppKit
import ConnorGraphCore
import ConnorGraphMemory
import ConnorGraphSearch
import ConnorGraphAgent
import ConnorGraphStore
import ConnorGraphAppSupport

struct AppStartupRootView<Content: View>: View {
    @Bindable var startupCoordinator: AppStartupCoordinator
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            if startupCoordinator.isInteractiveReady {
                content
                    .transition(.opacity)
            } else {
                AppInitializationView(startupCoordinator: startupCoordinator)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: startupCoordinator.isInteractiveReady)
        .task {
            await startupCoordinator.startIfNeeded()
        }
    }
}

private struct AppInitializationView: View {
    @Bindable var startupCoordinator: AppStartupCoordinator

    var body: some View {
        VStack(spacing: AppShellLayout.spaceL) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 72)
                .padding(.bottom, AppShellLayout.spaceS)
                .accessibilityHidden(true)

            VStack(spacing: AppShellLayout.spaceS) {
                Text("康纳同学")
                    .font(AppTypography.pageTitle)

                if startupCoordinator.phase == .failed {
                    Text("初始化失败")
                        .font(AppTypography.bodyEmphasis)
                        .foregroundStyle(.red)

                    Text(startupCoordinator.failureMessage ?? "无法完成应用初始化。")
                        .font(AppTypography.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .frame(maxWidth: 420)
                } else {
                    ProgressView()
                        .controlSize(.regular)
                        .accessibilityLabel("应用正在初始化")

                    Text(startupStatusText)
                        .font(AppTypography.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if startupCoordinator.phase == .failed {
                Button("重新尝试") {
                    Task { await startupCoordinator.retry() }
                }
                .buttonStyle(ConnorPrimaryButtonStyle())
                .controlSize(AppButtonLayout.controlSize)
            }
        }
        .padding(AppShellLayout.spaceXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var startupStatusText: String {
        switch startupCoordinator.phase {
        case .lightConstruction:
            "正在准备应用…"
        case .coreBootstrap:
            "正在加载本地数据…"
        case .interactiveReady, .contentReady, .maintenanceReady:
            "即将完成…"
        case .failed:
            "初始化失败"
        }
    }
}

struct AppShellView: View {
    let graph: AppFeatureGraph
    @ObservedObject var identityStore: AppUserIdentityStore
    @ObservedObject var noteImportModel: NoteImportViewModel
    var sendCommand: (AppCommand) -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var isPrimarySidebarVisible = true
    @State private var isIdentityPopoverPresented = false
    @State private var shellContentWidth: CGFloat = 0
    @State private var userRequestedSidebarHidden = false
    @AppStorage("workspaceEntriesExpanded") private var isWorkspaceEntriesExpanded = true

    private var selectionBinding: Binding<SidebarItem?> {
        Binding(
            get: { graph.shell.selection ?? .agentChat },
            set: { graph.shell.selection = $0 ?? .agentChat }
        )
    }

    private var identityButtonHelp: String {
        identityStore.currentUser.map { "打开用户菜单，当前用户：\($0.displayName)" } ?? "打开用户菜单，尚未登录"
    }

    /// 从会话列表等入口请求“添加康纳好友”时，在当前页面上方直接弹出加好友弹窗，
    /// 不切换左侧栏到人际关系页。
    private var addFriendPresented: Binding<Bool> {
        Binding(
            get: { graph.shell.addFriendRequestID != nil },
            set: { presented in
                if !presented { graph.shell.clearAddFriendRequest() }
            }
        )
    }
    @State private var topSearchKeyMonitor: Any?

    var body: some View {
        Group {
            if graph.aiConnections.showsWelcome {
                WelcomeLLMView(
                    model: graph.aiConnections,
                    openURL: graph.shellActions.openURL
                )
            } else {
                if shellContentWidth > 0 && shellContentWidth < 720 {
                    stackedContent
                } else {
                    HStack(spacing: 0) {
                        if isPrimarySidebarVisible {
                            workspaceNavigation
                                .frame(width: 320)
                                .frame(maxHeight: .infinity)
                                .background(AppShellColors.listBackground)
                            Divider()
                        }
                        CraftDetailPaneView(
                            graph: graph,
                            identityStore: identityStore,
                            selection: graph.shell.selection ?? .agentChat
                        )
                        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                        .background(ConnorCraftPalette.background)
                        .controlSize(AppButtonLayout.controlSize)
                    }
                }
        }
        }
        .onChange(of: identityStore.currentUser?.id) { _, _ in graph.miniApps.accountDidChange() }
        .onChange(of: graph.knowledgeCreator.snapshot.stage) { oldStage, newStage in
            // LLM 生成结束（进入预览/完成/冲突）时自动弹出后台“知识库发布进度”窗口；
            // 用户可提前关闭创作窗口，发布任务继续在后台执行。
            let attentionStages: Set<CloudKnowledgeCreatorStage> = [.preview, .completed, .conflict]
            if attentionStages.contains(newStage), !attentionStages.contains(oldStage) {
                openWindow(id: AppMenuPresentation.knowledgePublicationProgressWindowID)
            }
        }
        .onChange(of: identityStore.currentUser?.id) { _, _ in graph.miniApps.reload() }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    userRequestedSidebarHidden = isPrimarySidebarVisible
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isPrimarySidebarVisible.toggle()
                    }
                } label: {
                    Label(isPrimarySidebarVisible ? "隐藏主侧栏" : "显示主侧栏", systemImage: "sidebar.leading")
                }
                .disabled(shellContentWidth < 720)
                .help(shellContentWidth < 720 ? "窗口较窄，使用单栏导航" : (isPrimarySidebarVisible ? "隐藏主侧栏" : "显示主侧栏"))
            }

            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TopSearchTextField(
                        text: Binding(
                            get: { graph.globalSearch.query },
                            set: { graph.globalSearch.updateQuery($0) }
                        ),
                        isFocused: Binding(
                            get: { graph.globalSearch.isFieldFocused },
                            set: { focused in
                                if focused {
                                    graph.globalSearch.activateField()
                                } else {
                                    graph.globalSearch.deactivateField()
                                }
                            }
                        ),
                        placeholder: "搜索或发起对话",
                        focusRequestID: graph.shell.focusTopSearchRequestID,
                        onSubmit: { graph.globalSearch.performSelectedItem() },
                        onMoveUp: { graph.globalSearch.moveSelectionUp() },
                        onMoveDown: { graph.globalSearch.moveSelectionDown() },
                        onCancel: { graph.globalSearch.dismissOverlay() }
                    )
                    .frame(minWidth: widthClass.isCompactOrNarrow ? 150 : 220, idealWidth: 320, maxWidth: 420, minHeight: 18, idealHeight: 20, maxHeight: 22)
                    if !graph.globalSearch.query.isEmpty {
                        Button(action: { graph.globalSearch.clear() }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("清除搜索")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .frame(height: 28)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            ToolbarItemGroup(placement: .primaryAction) {
                KnowledgePublicationToolbarProgressButton(store: graph.knowledgeCreator) {
                    openWindow(id: AppMenuPresentation.knowledgePublicationProgressWindowID)
                }

                if noteImportModel.activitySummary.isVisible {
                    NoteImportToolbarProgressButton(summary: noteImportModel.activitySummary) {
                        openWindow(id: AppMenuPresentation.noteImportCenterWindowID)
                    }
                }
            }

            if #available(macOS 26.0, *) {
                identityToolbarItem.sharedBackgroundVisibility(.hidden)
            } else {
                identityToolbarItem
            }
        }
        .overlay(alignment: .topLeading) {
            BrowserBackgroundTaskRunnerView(model: graph.browser)
        }
        .overlay {
            if graph.globalSearch.isOverlayPresented && (!graph.globalSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !graph.globalSearch.historyEntries.isEmpty) {
                ZStack(alignment: .top) {
                    // 透明点击层：点击搜索面板之外的任意页面区域即关闭浮层。
                    // 面板本身叠加在其上层，仍正常响应；工具栏/搜索框区域在内容区之外不受影响。
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { graph.globalSearch.dismissOverlay() }
                        .accessibilityHidden(true)
                    AppGlobalSearchOverlayView(model: graph.globalSearch)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                .zIndex(20)
            }
        }
        .background(WindowTitlebarConfigurator())
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        shellContentWidth = proxy.size.width
                        applyResponsiveSidebar(width: proxy.size.width)
                    }
                    .onChange(of: proxy.size.width) { _, newWidth in
                        shellContentWidth = newWidth
                        withAnimation(.easeInOut(duration: 0.16)) {
                            applyResponsiveSidebar(width: newWidth)
                        }
                    }
            }
        )
        .environment(\.windowWidthClass, widthClass)
        .frame(minWidth: AppShellLayout.shellMinWidth, minHeight: AppShellLayout.shellMinHeight)
        .onAppear {
            if graph.shell.selection == nil {
                graph.shell.selection = .agentChat
            }
            graph.chatActions.session.reloadChatSessionsIfNeededAfterInitialLoad()
            installTopSearchKeyMonitorIfNeeded()
            graph.shellActions.activateSettingsSideEffects()
        }
        .onDisappear {
            removeTopSearchKeyMonitor()
        }
        .onReceive(AccountLedgerNotificationInbox.shared.$pendingURL) { raw in
            guard let raw, let url = URL(string: raw) else { return }; graph.chatActions.workspace.openDeepLink(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .connorSessionNotificationActivated)) { notification in
            guard let sessionID = notification.userInfo?["sessionID"] as? String else { return }
            sendCommand(.openSessionNotification(sessionID))
        }
        .onReceive(NotificationCenter.default.publisher(for: .connorImNotificationActivated)) { notification in
            if let conversationID = notification.userInfo?["imConversationID"] as? String {
                graph.shell.selection = .agentChat
                Task { await graph.im?.selectConversation(conversationID) }
            } else if notification.userInfo?["openContacts"] as? Bool == true {
                graph.shell.selection = .contacts
            }
        }
        .sheet(isPresented: addFriendPresented) {
            if let im = graph.im {
                ImAddFriendSheet(model: im, isPresented: addFriendPresented)
            }
        }
    }

    private var identityToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { isIdentityPopoverPresented.toggle() } label: {
                Group {
                    if let user = identityStore.currentUser {
                        IdentityAvatarView(
                            user: user,
                            size: 28,
                            revision: identityStore.avatarRevision,
                            showsBorder: false
                        )
                    } else {
                        Image(systemName: "person.fill")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 28, height: 28)
                            .background(Color.accentColor.opacity(0.16), in: Circle())
                    }
                }
                .frame(width: AppButtonLayout.iconButtonSize, height: AppButtonLayout.iconButtonSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(identityButtonHelp)
            .accessibilityLabel(identityButtonHelp)
            .popover(isPresented: $isIdentityPopoverPresented, arrowEdge: .bottom) {
                UserIdentityPopoverView(identityStore: identityStore) {
                    isIdentityPopoverPresented = false
                    graph.shell.selectSettingsSection(.identity)
                }
            }
        }
    }

    private var widthClass: AppWindowWidthClass {
        if shellContentWidth < AppShellLayout.phoneWidthThreshold { return .phone }
        if shellContentWidth < AppShellLayout.narrowWidthThreshold { return .narrow }
        if shellContentWidth < 720 { return .compact }
        return .regular
    }

    /// 窄窗口堆叠布局（narrow/phone）：列表/详情二选一，全屏堆叠，带滑动切换动画；
    /// 详情页始终提供返回入口，返回后回到列表。
    /// 朝朝 claw 式左栏：集中入口和最近会话在同一栏，功能列表原位替换。
    private var workspaceNavigation: some View {
        VStack(spacing: 0) {
            if (graph.shell.selection ?? .agentChat) == .agentChat {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isWorkspaceEntriesExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image("ConnorAvatar").resizable().scaledToFit().frame(width: 34, height: 34)
                            Text("康纳同学").font(AppTypography.paneTitle)
                            Spacer()
                            Image(systemName: isWorkspaceEntriesExpanded ? "chevron.up" : "chevron.down")
                                .font(AppTypography.captionEmphasis)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isWorkspaceEntriesExpanded ? "收起功能按钮" : "展开功能按钮")
                    .accessibilityLabel("功能按钮区")
                    .accessibilityValue(isWorkspaceEntriesExpanded ? "已展开" : "已收起")

                    HStack {
                        Button { sendCommand(.shortcut(.newSession)) } label: { Label("新建会话", systemImage: "square.and.pencil").frame(minWidth: 92, minHeight: 24) }
                            .buttonStyle(ConnorPrimaryButtonStyle())
                        Button { sendCommand(.newNote) } label: { Label("新建笔记", systemImage: "note.text").frame(minWidth: 92, minHeight: 24) }
                            .buttonStyle(ConnorSecondaryButtonStyle())
                    }
                    if isWorkspaceEntriesExpanded {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            workspaceEntry(.mail, "邮件", "envelope")
                            workspaceEntry(.contacts, "人际关系", "person.2")
                            workspaceEntry(.calendar, "日历", "calendar")
                            workspaceEntry(.rss, "RSS 阅读", "dot.radiowaves.left.and.right")
                            workspaceEntry(.knowledgeMarketplace, "知识市场", "books.vertical")
                            workspaceEntry(.scheduledTasks, "定时任务", "clock")
                            workspaceEntry(.interactiveWeb, "互动网页", "globe")
                            workspaceEntry(.miniApps, "小程序", "square.grid.2x2")
                            workspaceEntry(.ledger, "财务", "wallet.pass")
                            workspaceEntry(.llmSettings, "设置", "gearshape")
                        }
                    }
                }
                .padding(16)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, AppShellLayout.spaceM)
            } else {
                HStack {
                    Button {
                        _ = graph.shell.select(.agentChat)
                    } label: { Label("返回工作入口", systemImage: "chevron.left").font(.system(size: 14)).frame(minHeight: 48) }
                    .buttonStyle(.plain)
                    .foregroundStyle(ConnorCraftPalette.accent)
                    Spacer()
                }.padding(16)
            }
            Divider()
            CraftListPaneView(graph: graph, selection: selectionBinding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .controlSize(AppButtonLayout.controlSize)
        }
    }

    private func workspaceEntry(_ route: SidebarItem, _ title: String, _ icon: String) -> some View {
        Button { _ = graph.shell.select(route) } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).font(.system(size: 18)).frame(width: 20)
                Text(title).font(.system(size: 14, weight: .medium)).lineLimit(1)
            }
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .padding(.horizontal, 10)
                .background(ConnorCraftPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .foregroundStyle(ConnorCraftPalette.foreground)
    }

    private var stackedContent: some View {
        ZStack {
            if isDetailActive {
                CraftDetailPaneView(
                    graph: graph,
                    identityStore: identityStore,
                    selection: graph.shell.selection ?? .agentChat, compactLedger: true
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.12))
                .controlSize(AppButtonLayout.controlSize)
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .overlay(alignment: .topLeading) {
                    if let backAction = stackedBackAction {
                        Button(action: backAction) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: AppShellLayout.stackedBackButtonIconSize, weight: .bold))
                                .frame(width: AppShellLayout.stackedBackButtonSize, height: AppShellLayout.stackedBackButtonSize)
                        }
                        .buttonStyle(ConnorSecondaryButtonStyle())
                        .controlSize(.regular)
                        .padding(.horizontal, AppShellLayout.spaceM)
                        .padding(.top, AppShellLayout.spaceS)
                        .help("返回")
                        .accessibilityLabel("返回")
                    }
                }
            } else {
                workspaceNavigation
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppShellColors.listBackground)
                .controlSize(AppButtonLayout.controlSize)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isDetailActive)
    }

    /// 窄窗口堆叠布局下当前路由是否处于“详情”页（需要展示返回按钮并隐藏列表）。
    private var isDetailActive: Bool {
        let route = graph.shell.selection ?? .agentChat
        switch route {
        case .agentChat:
            if let im = graph.im, im.selectedConversationId != nil { return true }
            return graph.chat.sessions.selectedSessionID != nil
        case .mail:
            return graph.mail.selectedMessageID != nil
        case .rss:
            return graph.rss.selectedItemID != nil
        case .interactiveWeb:
            return graph.interactiveWeb.selectedProjectID != nil
        case .miniApps:
            return graph.miniApps.selectedAppID != nil
        case .ledger:
            return graph.ledger?.detailActive == true || graph.ledger?.section == "总览"
        case .contacts:
            return graph.contacts.selectedContactID != nil
        default:
            // 设置/自动化等页面本身即详情形态，直接全屏展示。
            return true
        }
    }

    /// 窄窗口堆叠布局下详情页顶部的返回动作；聊天/IM 详情在头部自带返回按钮，这里不再叠加。
    private var stackedBackAction: (() -> Void)? {
        let route = graph.shell.selection ?? .agentChat
        switch route {
        case .agentChat:
            return {
                if let im = graph.im { Task { await im.selectConversation(nil) } }
                graph.chatActions.session.clearSelectedChatSession()
            }
        case .mail:
            return { graph.mail.clearMessageSelection() }
        case .rss:
            return { graph.rss.clearItemSelection() }
        case .interactiveWeb:
            return { graph.interactiveWeb.clearSelection() }
        case .miniApps:
            return { graph.miniApps.selectedAppID = nil }
        case .ledger:
            if graph.ledger?.section == "总览",graph.ledger?.form.isEmpty == true { return nil }
            return { graph.ledger?.back() }
        case .contacts:
            return { graph.contacts.clearContactSelection() }
        default:
            return { _ = graph.shell.select(.agentChat) }
        }
    }

    private func applyResponsiveSidebar(width: CGFloat) {
        if width >= 720 && !userRequestedSidebarHidden { isPrimarySidebarVisible = true }
    }

    private func installTopSearchKeyMonitorIfNeeded() {
        guard topSearchKeyMonitor == nil else { return }
        topSearchKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let shortcut = graph.inputSettings.shortcut(for: .focusTopSearch)
            guard shortcut.matches(
                character: event.charactersIgnoringModifiers,
                isCommandDown: event.modifierFlags.contains(.command),
                isShiftDown: event.modifierFlags.contains(.shift),
                isControlDown: event.modifierFlags.contains(.control),
                isOptionDown: event.modifierFlags.contains(.option)
            ) else {
                return event
            }
            graph.shell.requestTopSearchFocus()
            return nil
        }
    }

    private func removeTopSearchKeyMonitor() {
        if let topSearchKeyMonitor {
            NSEvent.removeMonitor(topSearchKeyMonitor)
            self.topSearchKeyMonitor = nil
        }
    }

}

private struct WindowTitlebarConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { configure(window: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { configure(window: nsView.window) }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        window.styleMask.remove(.fullSizeContentView)
        window.titlebarAppearsTransparent = false
        window.titleVisibility = .visible
        window.isMovableByWindowBackground = false
        let minimumSize = NSSize(
            width: AppShellLayout.shellMinWidth,
            height: AppShellLayout.shellMinHeight
        )
        if window.minSize != minimumSize {
            window.minSize = minimumSize
            window.contentMinSize = minimumSize
        }
    }
}
