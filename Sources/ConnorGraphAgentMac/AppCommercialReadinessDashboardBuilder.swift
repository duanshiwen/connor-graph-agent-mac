import Foundation
import ConnorGraphAgent
import ConnorGraphAppSupport

struct AppCommercialReadinessDashboardBuilder {
    func build(
        chatSessions: [AgentSession],
        activeChatSession: AgentSession,
        governanceConfig: AppSessionGovernanceConfig,
        artifactDirectoriesReady: Bool,
        automationConfig: ProductOSAutomationConfig,
        graphMemoryDashboard: GraphMemoryDashboard
    ) -> CommercialReadinessDashboard {
        let input = CommercialReadinessSnapshotBuilder().build(
            sessions: chatSessions.isEmpty ? [activeChatSession] : chatSessions,
            governanceConfig: governanceConfig,
            artifactDirectoriesReady: artifactDirectoriesReady,
            automationConfig: automationConfig,
            graphMemoryDashboard: graphMemoryDashboard,
            shell: .default,
            settingsPanelsReady: true
        )
        return CommercialReadinessGate().evaluate(input)
    }
}
