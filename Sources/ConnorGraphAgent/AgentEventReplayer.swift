import Foundation
import ConnorGraphCore

public enum AgentEventReplayError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedKind(AgentEventKind)

    public var errorDescription: String? {
        switch self {
        case .unsupportedKind(let kind): "Unsupported persisted agent event kind: \(kind.rawValue)"
        }
    }
}

public struct AgentEventReplayer: Sendable {
    private let decoder: JSONDecoder

    public init() {
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public func replay(_ event: PersistedAgentEvent) throws -> AgentEvent {
        let data = try event.ordinaryReplayData()
        switch event.kind {
        case .runStarted:
            return .runStarted(try decoder.decode(AgentRunStartedEvent.self, from: data))
        case .turnStarted:
            return .turnStarted(try decoder.decode(AgentTurnStartedEvent.self, from: data))
        case .turnCompleted:
            return .turnCompleted(try decoder.decode(AgentTurnCompletedEvent.self, from: data))
        case .promptAssembled:
            return .promptAssembled(try decoder.decode(AgentPromptAssembledEvent.self, from: data))
        case .textDelta:
            return .textDelta(try decoder.decode(AgentTextDeltaEvent.self, from: data))
        case .textComplete:
            return .textComplete(try decoder.decode(AgentTextCompleteEvent.self, from: data))
        case .instructionApplied:
            return .instructionApplied(try decoder.decode(AgentMessage.self, from: data))
        case .generationInterrupted:
            return .generationInterrupted(try decoder.decode(AgentMessage.self, from: data))
        case .assistantMessageCreated:
            return .assistantMessageCreated(try decoder.decode(AgentMessage.self, from: data))
        case .toolRequested:
            return .toolRequested(try decoder.decode(AgentToolCall.self, from: data))
        case .toolApproved:
            return .toolApproved(try decoder.decode(AgentToolCall.self, from: data))
        case .toolStarted:
            return .toolStarted(try decoder.decode(AgentToolCall.self, from: data))
        case .toolProgress:
            return .toolProgress(try decoder.decode(AgentToolProgressEvent.self, from: data))
        case .toolFinished:
            return .toolFinished(try decoder.decode(AgentToolResult.self, from: data))
        case .toolFailed:
            return .toolFailed(try decoder.decode(AgentToolFailure.self, from: data))
        case .permissionRequested:
            return .permissionRequested(try decoder.decode(AgentPermissionRequest.self, from: data))
        case .permissionResolved:
            return .permissionResolved(try decoder.decode(AgentPermissionDecision.self, from: data))
        case .budgetWarning:
            return .budgetWarning(try decoder.decode(AgentBudgetWarning.self, from: data))
        case .compactionStarted:
            return .compactionStarted(try decoder.decode(AgentCompactionStartedEvent.self, from: data))
        case .compactionCompleted:
            return .compactionCompleted(try decoder.decode(AgentCompactionCompletedEvent.self, from: data))
        case .compactionFailed:
            return .compactionFailed(try decoder.decode(AgentCompactionFailedEvent.self, from: data))
        case .sessionStatusChanged:
            throw AgentEventReplayError.unsupportedKind(event.kind)
        case .sessionLabelsChanged:
            return .sessionLabelsChanged(try decoder.decode(AgentSessionGovernanceEvent.self, from: data))
        case .sessionArchived:
            return .sessionArchived(try decoder.decode(AgentSessionGovernanceEvent.self, from: data))
        case .sessionRestored:
            return .sessionRestored(try decoder.decode(AgentSessionGovernanceEvent.self, from: data))
        case .artifactCreated:
            return .artifactCreated(try decoder.decode(AgentSessionArtifactEvent.self, from: data))
        case .sourceRegistryChanged:
            return .sourceRegistryChanged(try decoder.decode(AgentProductOSRegistryEvent.self, from: data))
        case .retiredRegistryChange:
            return .retiredRegistryChange(try decoder.decode(AgentProductOSRegistryEvent.self, from: data))
        case .automationTriggered:
            return .automationTriggered(try decoder.decode(AgentAutomationPlaceholderEvent.self, from: data))
        case .graphMemoryProposed:
            return .graphMemoryProposed(try decoder.decode(AgentGraphMemoryLifecycleEvent.self, from: data))
        case .graphMemoryCommitted:
            return .graphMemoryCommitted(try decoder.decode(AgentGraphMemoryLifecycleEvent.self, from: data))
        case .graphMemoryHeld:
            return .graphMemoryHeld(try decoder.decode(AgentGraphMemoryLifecycleEvent.self, from: data))
        case .runFailed:
            return .runFailed(try decoder.decode(AgentRunFailure.self, from: data))
        case .runCompleted:
            return .runCompleted(try decoder.decode(AgentRunCompletedEvent.self, from: data))
        }
    }

    public func replay(_ events: [PersistedAgentEvent]) throws -> [AgentEvent] {
        try events.filter { $0.kind != .sessionStatusChanged }.map(replay)
    }
}

extension PersistedAgentEvent {
    func ordinaryReplayData() throws -> Data {
        let data = Data(payloadJSON.utf8)
        switch kind {
        case .toolRequested, .toolApproved, .toolStarted, .toolFinished, .toolFailed, .toolProgress, .permissionRequested:
            struct Header: Decodable { let name, toolName, argumentsJSON, contentJSON, contentText: String? }
            let header = try JSONDecoder().decode(Header.self, from: data)
            guard !AgentToolCall.blocksInvocation(header.name, json: header.argumentsJSON),
                  !AgentToolCall.isFinanceName(header.toolName) else { throw AgentEventReplayError.unsupportedKind(kind) }
            if kind == .toolFinished, AgentToolCall.blocksOutput(header.toolName, json: header.contentJSON, text: header.contentText) {
                throw AgentEventReplayError.unsupportedKind(kind)
            }
        case .artifactCreated:
            struct Artifact: Decodable { let artifactKind, path: String? }
            let artifact = try JSONDecoder().decode(Artifact.self, from: data)
            guard !AgentToolCall.blocksArtifact(artifact.artifactKind, path: artifact.path)
            else { throw AgentEventReplayError.unsupportedKind(kind) }
        default: break
        }
        return data
    }
}
