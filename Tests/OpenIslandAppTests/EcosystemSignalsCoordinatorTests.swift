import Testing
@testable import OpenIslandApp

@MainActor
struct EcosystemSignalsCoordinatorTests {
    @Test("Browser activity and Codex gate polling are opt-in")
    func pollingDefaults() {
        let coordinator = EcosystemSignalsCoordinator()
        #expect(!coordinator.automationEnabled)
        #expect(!coordinator.codexEnabled)
    }
}

@MainActor
struct ClaudeUsagePollingTests {
    @Test("Claude usage refreshes less often on battery")
    func batteryInterval() {
        #expect(HookInstallationCoordinator.claudeUsagePollInterval(onAC: true) == .seconds(5))
        #expect(HookInstallationCoordinator.claudeUsagePollInterval(onAC: false) == .seconds(60))
    }
}
