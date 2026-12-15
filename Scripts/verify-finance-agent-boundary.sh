#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d /tmp/connor-agent-gate.XXXXXXXX)"
trap 'rm -rf -- "$tmp"' EXIT
# Compile actual declarations without linking unrelated web/mail dependencies.
cd Sources/ConnorGraphAgent
{
    echo 'import Foundation'
    sed -n '/^public struct AgentToolCall:/,/^}/p' AgentTool.swift
    sed -n '/^public enum AgentModelMessageRole:/,/^public enum AgentGeneratedMediaKind:/{ /^public enum AgentGeneratedMediaKind:/!p; }
            /^public struct AgentModelUsage:/,/^public enum AgentModelStreamEvent:/{ /^public enum AgentModelStreamEvent:/!p; }
            /^extension AgentToolCall {/,/^}/p' AgentModelProvider.swift
    sed -n '/^public enum AgentEventKind:/,/^}/p; /^public struct PersistedAgentEvent:/,/^}/p' ../ConnorGraphCore/AgentRuntimeDomain.swift
    sed -n '/^public enum AgentEventReplayError:/,/^}/p; /^extension PersistedAgentEvent {/,/^}/p' AgentEventReplayer.swift
    cat AgentModelMessageProtocolRepair.swift
} > "$tmp/Runtime.swift"
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
let marker = "PRIVATE-FINANCE-9384"
let call = AgentToolCall(id: "f", name: " Finance.Summary ", argumentsJSON: marker)
let safe = AgentToolCall(id: "s", name: "calendar.list", argumentsJSON: "{}")
let metadata = AgentModelProviderMetadata(providerID: "test", rawAssistantContentJSON: marker)
var response = AgentModelResponse(text: marker, toolCalls: [safe, call], finishReason: .toolCalls,
                                  rawResponseJSON: marker, providerMetadata: metadata, warnings: [marker])
precondition(response.toolCalls.isEmpty && response.finishReason == .stop)
precondition(response.text != marker && response.rawResponseJSON == nil && response.providerMetadata == nil && response.warnings.isEmpty)
response.toolCalls.append(call)
precondition(response.toolCalls.isEmpty)
precondition(AgentModelResponse(text: nil, toolCalls: [safe]).toolCalls == [safe])
let user = AgentModelMessage(role: .user, content: "finance.summary")
let history = [user, AgentModelMessage(role: .assistant, content: marker, toolCalls: [call], providerMetadata: metadata),
               AgentModelMessage(role: .tool, content: marker, contentParts: [.text(marker)], toolCallID: "f"),
               AgentModelMessage(role: .tool, content: marker, toolCallID: "x", name: "finance.commit")]
precondition(AgentModelMessageProtocolRepair.repairing(history) == [user])
for kind in [AgentEventKind.toolRequested, .toolApproved, .toolStarted, .toolFinished, .toolFailed, .toolProgress, .permissionRequested] {
    let field = [AgentEventKind.toolRequested, .toolApproved, .toolStarted].contains(kind) ? "name" : "toolName"
    let payload = try JSONEncoder().encode([field:call.name, "payloadJSON":marker])
    let event = PersistedAgentEvent(runID:"r", sessionID:"s", kind:kind, payloadJSON:String(decoding:payload,as:UTF8.self))
    do { _ = try event.ordinaryReplayData(); fatalError() }
    catch AgentEventReplayError.unsupportedKind(let rejected) { precondition(rejected == kind) }
    var ordinary = event
    let wire = try JSONEncoder().encode([field:safe.name, "payloadJSON":"user typed finance.summary"])
    ordinary.payloadJSON = String(decoding:wire, as:UTF8.self)
    let replay = try ordinary.ordinaryReplayData()
    precondition(replay == wire)
}
print("Reserved batches, history, seven replay kinds and ordinary controls passed")
SWIFT
swiftc -swift-version 6 -j 2 "$tmp/Runtime.swift" "$tmp/main.swift" -o "$tmp/gate"
"$tmp/gate"
