import Foundation
import ConnorGraphCore

public struct AgentChatRequest: Sendable, Equatable {
    public var browserReadOnly: Bool = false
    public var runID: String
    public var sessionID: String
    public var groupID: String
    public var userMessage: String
    public var currentUserMessageID: String?
    public var sessionSummary: AgentSessionSummary?
    public var recentMessages: [AgentMessage]
    public var permissionMode: AgentPermissionMode
    public var attachmentRefs: [AgentMessageAttachmentRef]
    public var attachmentContextPlan: AttachmentContextPlan
    public var conversationSummaryState: ConversationSummaryState?
    /// Relationship-aware Person Registry entries explicitly mentioned in the current user turn.
    public var explicitPersonContexts: [PersonContextSnapshot]
    /// Structured people explicitly selected in Composer for this turn.
    public var personReferences: [PersonReference]

    public init(
        runID: String = UUID().uuidString,
        sessionID: String,
        groupID: String = "default",
        userMessage: String,
        currentUserMessageID: String? = nil,
        sessionSummary: AgentSessionSummary? = nil,
        recentMessages: [AgentMessage] = [],
        permissionMode: AgentPermissionMode = .askToWrite,
        attachmentRefs: [AgentMessageAttachmentRef] = [],
        attachmentContextPlan: AttachmentContextPlan = AttachmentContextPlan(),
        conversationSummaryState: ConversationSummaryState? = nil,
        explicitPersonContexts: [PersonContextSnapshot] = []
    ) {
        self.init(
            runID: runID,
            sessionID: sessionID,
            groupID: groupID,
            userMessage: userMessage,
            currentUserMessageID: currentUserMessageID,
            sessionSummary: sessionSummary,
            recentMessages: recentMessages,
            permissionMode: permissionMode,
            attachmentRefs: attachmentRefs,
            attachmentContextPlan: attachmentContextPlan,
            conversationSummaryState: conversationSummaryState,
            explicitPersonContexts: explicitPersonContexts,
            personReferences: []
        )
    }

    public init(
        runID: String = UUID().uuidString,
        sessionID: String,
        groupID: String = "default",
        userMessage: String,
        currentUserMessageID: String? = nil,
        sessionSummary: AgentSessionSummary? = nil,
        recentMessages: [AgentMessage] = [],
        permissionMode: AgentPermissionMode = .askToWrite,
        attachmentRefs: [AgentMessageAttachmentRef] = [],
        attachmentContextPlan: AttachmentContextPlan = AttachmentContextPlan(),
        conversationSummaryState: ConversationSummaryState? = nil,
        explicitPersonContexts: [PersonContextSnapshot] = [],
        personReferences: [PersonReference]
    ) {
        self.runID = runID
        self.sessionID = sessionID
        self.groupID = groupID
        self.userMessage = userMessage
        self.currentUserMessageID = currentUserMessageID
        self.sessionSummary = sessionSummary
        self.recentMessages = recentMessages
        self.permissionMode = permissionMode
        self.attachmentRefs = attachmentRefs
        self.attachmentContextPlan = attachmentContextPlan
        self.conversationSummaryState = conversationSummaryState
        self.explicitPersonContexts = explicitPersonContexts
        self.personReferences = personReferences
    }

    public var normalizedPrompt: String {
        let personContext = AgentPersonContextSection(references: personReferences)?.renderedText
        let currentUserMessage = [personContext, userMessage]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let basePrompt = AgentChatPromptContext(
            userPrompt: currentUserMessage,
            sessionSummary: sessionSummary,
            recentMessages: recentMessages,
            explicitPersonContexts: explicitPersonContexts
        ).renderedPrompt
            return basePrompt
    }
}

public protocol AgentBackend: Sendable {
    func chat(_ request: AgentChatRequest) -> AsyncThrowingStream<AgentEvent, Error>
    func abort(runID: String)
    func resolveApproval(_ approval: AgentPendingApproval, status: AgentPendingApprovalStatus, reason: String, actor: String) async throws
    func updatePermissionMode(_ mode: AgentPermissionMode) async
}

public extension AgentBackend {
    func abort(runID: String) {}
    func resolveApproval(_ approval: AgentPendingApproval, status: AgentPendingApprovalStatus, reason: String, actor: String = "human-reviewer") async throws {}
    func updatePermissionMode(_ mode: AgentPermissionMode) async {}
}

public typealias GraphAgentBackend = AgentBackend

public struct AgentLoopBackend<Provider: AgentModelProvider>: AgentBackend {
    public var loopController: AgentLoopController<Provider>

    public init(loopController: AgentLoopController<Provider>) {
        self.loopController = loopController
    }

    public func chat(_ request: AgentChatRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        loopController.run(request)
    }

    public func abort(runID: String) {
        loopController.abort(runID: runID)
    }

    public func resolveApproval(_ approval: AgentPendingApproval, status: AgentPendingApprovalStatus, reason _: String, actor _: String) async throws {
        await loopController.resolveApproval(approval, status: status)
    }

    public func updatePermissionMode(_ mode: AgentPermissionMode) async {
        await loopController.updatePermissionMode(mode)
    }
}
