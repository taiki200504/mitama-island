import AppKit
import Foundation
import Observation
import os
import OpenIslandCore
import SwiftUI

extension Notification.Name {
    /// Posted by `AppModel.showOnboarding()` to ask `SettingsView` to
    /// switch to the Setup tab. Lets the empty-state CTAs deliver the
    /// user to the right place without `SettingsView`'s `@State` having
    /// to leak into `AppModel`.
    static let openIslandSelectSetupTab = Notification.Name("openIslandSelectSetupTab")

    /// Carries the tab's raw value in `object`. Used by the harness to walk
    /// every pane, and by anything else that needs to land on a specific one.
    static let openIslandSelectSettingsTab = Notification.Name("openIslandSelectSettingsTab")
}

@MainActor
@Observable
final class AppModel {
    private static let soundMutedDefaultsKey = "overlay.sound.muted"
    private static let showDockIconDefaultsKey = "app.showDockIcon"
    private static let showsMenuBarIconDefaultsKey = "general.showsMenuBarIcon"
    private static let hapticFeedbackEnabledDefaultsKey = "app.hapticFeedbackEnabled"
    private static let islandRightSlotDefaultsKey = "appearance.island.v6.rightSlot"
    private static let islandCenterLabelDefaultsKey = "appearance.island.v6.centerLabel"
    private static let showCodexUsageDefaultsKey = "app.showCodexUsage"
    private static let completionReplyEnabledDefaultsKey = "feature.completionReply.enabled"
    /// Set once, the first time an installed copy runs, so the login-item
    /// registration below never fights a user who turned it back off.
    private static let launchAtLoginPromptedDefaultsKey = "launchAtLogin.autoRegistered"
    /// How long a session restored from the registry stays on the list before
    /// process discovery has confirmed it is still alive.
    private static let restoredSessionVisibilityWindow: TimeInterval = 30 * 60
    private static let legacyIslandSessionStateIndicatorDefaultsKey = "appearance.island.v8.stateIndicator"
    private static let legacyIslandSessionGroupDefaultsKey = "appearance.island.v8.sessionGroup"
    private static let legacyIslandSessionSortDefaultsKey = "appearance.island.v8.sessionSort"
    private static let legacyCompletedStaleThresholdDefaultsKey = "appearance.island.v8.completedStaleThreshold"
    private static let appearanceProfileSettingsDefaultsKey = "appearance.island.v8.settingsProfile"
    private static let legacyCameraReferenceURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("Open Island", isDirectory: true)
            .appendingPathComponent("face-reference.json")
    }()
    private static let legacyFaceGateDefaultsKeys = [
        "cameraGesture.requiresFaceMatch",
        "cameraGesture.faceMatchThreshold"
    ]

    private static let syntheticClaudeSessionPrefix = "claude-process:"
    private static let liveSessionStalenessWindow: TimeInterval = 15 * 60
    private static let jumpOverlayDismissLeadTime: Duration = .milliseconds(20)
    private static let agentsGridObservedSequenceLimit = 512
    /// Fallback used before any window exists; the live value comes from
    /// `settings.behaviour.hoverDuration`.
    static let hoverOpenDelay: TimeInterval = BehaviourSettings.Defaults.hoverDuration

    struct AcceptanceStep: Identifiable {
        let id: String
        let title: String
        let detail: String
        let isComplete: Bool
    }

    let lang = LanguageManager.shared
    let settings: SettingsStore

    /// Focus, screen lock and screen sharing — the moments the user asked us to
    /// hold the panel back.
    let quietScenes: QuietSceneMonitor
    /// 画面共有中に机を隠す1枚。設定が off のあいだは何も作らない。
    private let desktopCover = DesktopCoverController()

    /// The screen locking and unlocking, for the unlock greeting. Distinct
    /// from `quietScenes`, which only polls whether the screen is obscured
    /// right now — this wants the moment itself.
    @ObservationIgnored let screenLockWatcher = ScreenLockWatcher()
    /// Raphael.app の「ジャービス」の呼びかけ（分散通知）。島を開いて状態を1行出すだけ。
    @ObservationIgnored let jarvisSummonWatcher = JarvisSummonWatcher()
    /// 開いた島に出すラファエルの状態。照合中以外はしばらくすると消える。
    var jarvisSummon: JarvisSummon?
    @ObservationIgnored private var jarvisSummonClearTask: Task<Void, Never>?
    static let jarvisSummonLingerSeconds: TimeInterval = 12

    var state = SessionState() {
        didSet {
            _cachedSessionBuckets = nil
            pruneAgentsGridObservationTicketsIfNeeded()
            bridgeServer.updateStateSnapshot(state)
        }
    }
    @ObservationIgnored private var _cachedSessionBuckets: (primary: [AgentSession], restored: [AgentSession], overflow: [AgentSession])?

    /// Monotonic ticket assigned the first time a session ID shows up in the
    /// closed-island's right-slot surfaced set. Drives the grid's display
    /// order: newly-surfaced sessions always land at the end, and a session
    /// that briefly leaves (e.g. attachment flip) keeps its old slot when it
    /// returns. Persists for the process lifetime; session IDs are UUIDs so
    /// accumulation over time is bounded in practice.
    @ObservationIgnored private var _agentsGridObservedSequence: [String: Int] = [:]
    @ObservationIgnored private var _agentsGridNextTicket: Int = 0
    var selectedSessionID: String?
    let hooks = HookInstallationCoordinator()
    let overlay: OverlayUICoordinator
    let discovery: SessionDiscoveryCoordinator
    let monitoring = ProcessMonitoringCoordinator()
    let codexAppServer = CodexAppServerCoordinator()
    @ObservationIgnored var paseoQuestions: PaseoQuestionCoordinator
    private var paseoDelegatedSessionIDs: Set<String> = [] {
        didSet { _cachedSessionBuckets = nil }
    }
    private func liveLocalCodexParent(of child: AgentSession) -> AgentSession? {
        guard child.tool == .codex, let parentID = child.codexMetadata?.parentThreadID,
              parentID != child.id, let parent = state.session(id: parentID),
              parent.tool == .codex, parent.origin == .live, !parent.isSessionEnded,
              parent.attachmentState.isLive,
              parent.isProcessAlive || (parent.isHookManaged && parent.phase != .completed) else { return nil }
        return parent
    }

    private var delegatedSessionIDs: Set<String> {
        let local = state.sessions.compactMap { child -> String? in
            guard child.permissionRequest?.paseoContext == nil,
                  child.questionPrompt == nil, child.phase != .waitingForAnswer,
                  liveLocalCodexParent(of: child) != nil else { return nil }
            return child.id
        }
        return paseoDelegatedSessionIDs.union(local)
    }

    func localCodexQuestionSourceTitle(sessionID: String) -> String? {
        guard let child = state.session(id: sessionID),
              child.questionPrompt != nil || child.phase == .waitingForAnswer,
              let parent = liveLocalCodexParent(of: child) else { return nil }
        return "\(child.title)（親: \(parent.title)）"
    }

    @ObservationIgnored private var paseoLookupSessionIDs: Set<String> = []
    @ObservationIgnored private var paseoLookedUpSessionIDs: Set<String> = []
    @ObservationIgnored private var paseoDeferredEvents: [String: AgentEvent] = [:]
    @ObservationIgnored private var paseoBindingLookupTask: Task<Void, Never>?
    var paseoConnectionState: PaseoConnectionState = .checking
    var forwardedQuestionTargets: [String: String] = [:]
    @ObservationIgnored private var forwardedQuestionOriginals: [String: AgentSession] = [:]
    @ObservationIgnored private var forwardedQuestionSnapshots: [String: AgentSession] = [:]
    @ObservationIgnored private var paseoQuestionOrder: [String: Int] = [:]
    @ObservationIgnored private var paseoQuestionTicket = 0
    var paseoSendingSessionIDs: Set<String> = []
    /// Delivery succeeded; waiting for post-answer progress on the Paseo session.
    var paseoConfirmingResumeSessionIDs: Set<String> = []
    var paseoErrors: [String: String] = [:]
    var paseoSuccesses: [String: String] = [:]
    private var paseoAnswerFollowthroughs: [String: PaseoAnswerFollowthrough] = [:]
    /// Progress seen on the target session while delivery is still in flight.
    @ObservationIgnored private var paseoAnswerSendingTracks: [String: (track: PaseoAnswerFollowthrough, evidence: PaseoResumeEvidence?)] = [:]
    @ObservationIgnored private var paseoFollowthroughWatchTask: Task<Void, Never>?
    var paseoModeLabels: [String: String] = [:]
    @ObservationIgnored private var paseoSDKQuestionPromptIDs: [String: UUID] = [:]
    let updateChecker = UpdateChecker()

    var notchStatus: NotchStatus {
        get { overlay.notchStatus }
        set { overlay.notchStatus = newValue }
    }
    var notchOpenReason: NotchOpenReason? {
        get { overlay.notchOpenReason }
        set { overlay.notchOpenReason = newValue }
    }
    var islandSurface: IslandSurface {
        get { overlay.islandSurface }
        set { overlay.islandSurface = newValue }
    }
    var isOverlayVisible: Bool { overlay.isOverlayVisible }
    var isOverlayCloseTransitionPending: Bool { overlay.isCloseTransitionPending }
    var isCodexSetupBusy: Bool { hooks.isCodexSetupBusy }
    var isClaudeHookSetupBusy: Bool { hooks.isClaudeHookSetupBusy }
    var isClaudeUsageSetupBusy: Bool { hooks.isClaudeUsageSetupBusy }
    var codexHookStatus: CodexHookInstallationStatus? { hooks.codexHookStatus }
    var claudeHookStatus: ClaudeHookInstallationStatus? { hooks.claudeHookStatus }
    var claudeStatusLineStatus: ClaudeStatusLineInstallationStatus? { hooks.claudeStatusLineStatus }
    var claudeUsageSnapshot: ClaudeUsageSnapshot? { hooks.claudeUsageSnapshot }
    var codexUsageSnapshot: CodexUsageSnapshot? { hooks.codexUsageSnapshot }
    var hooksBinaryURL: URL? { hooks.hooksBinaryURL }
    var codexHooksInstalled: Bool { hooks.codexHooksInstalled }
    var claudeHooksInstalled: Bool { hooks.claudeHooksInstalled }
    var qoderHooksInstalled: Bool { hooks.qoderHooksInstalled }
    var qwenCodeHooksInstalled: Bool { hooks.qwenCodeHooksInstalled }
    var factoryHooksInstalled: Bool { hooks.factoryHooksInstalled }
    var codebuddyHooksInstalled: Bool { hooks.codebuddyHooksInstalled }
    var qoderHookStatus: ClaudeHookInstallationStatus? { hooks.qoderHookStatus }
    var qwenCodeHookStatus: ClaudeHookInstallationStatus? { hooks.qwenCodeHookStatus }
    var factoryHookStatus: ClaudeHookInstallationStatus? { hooks.factoryHookStatus }
    var codebuddyHookStatus: ClaudeHookInstallationStatus? { hooks.codebuddyHookStatus }
    var isQoderHookSetupBusy: Bool { hooks.isQoderHookSetupBusy }
    var isQwenCodeHookSetupBusy: Bool { hooks.isQwenCodeHookSetupBusy }
    var isFactoryHookSetupBusy: Bool { hooks.isFactoryHookSetupBusy }
    var isCodebuddyHookSetupBusy: Bool { hooks.isCodebuddyHookSetupBusy }
    var openCodePluginInstalled: Bool { hooks.openCodePluginInstalled }
    var claudeUsageInstalled: Bool { hooks.claudeUsageInstalled }
    var claudeHookStatusTitle: String { hooks.claudeHookStatusTitle }
    var claudeHookStatusSummary: String { hooks.claudeHookStatusSummary }
    var claudeUsageStatusTitle: String { hooks.claudeUsageStatusTitle }
    var claudeUsageStatusSummary: String { hooks.claudeUsageStatusSummary }
    var claudeUsageSummaryText: String? { hooks.claudeUsageSummaryText }
    var codexUsageStatusTitle: String { hooks.codexUsageStatusTitle }
    var codexUsageStatusSummary: String { hooks.codexUsageStatusSummary }
    var codexUsageSummaryText: String? { hooks.codexUsageSummaryText }
    var openCodePluginStatus: OpenCodePluginInstallationStatus? { hooks.openCodePluginStatus }
    var isOpenCodeSetupBusy: Bool { hooks.isOpenCodeSetupBusy }
    var openCodePluginStatusTitle: String { hooks.openCodePluginStatusTitle }
    var openCodePluginStatusSummary: String { hooks.openCodePluginStatusSummary }
    var claudeHealthReport: HookHealthReport? { hooks.claudeHealthReport }
    var codexHealthReport: HookHealthReport? { hooks.codexHealthReport }
    var cursorHooksInstalled: Bool { hooks.cursorHooksInstalled }
    var isCursorHookSetupBusy: Bool { hooks.isCursorHookSetupBusy }
    var cursorHookStatus: CursorHookInstallationStatus? { hooks.cursorHookStatus }
    var cursorHookStatusTitle: String { hooks.cursorHookStatusTitle }
    var cursorHookStatusSummary: String { hooks.cursorHookStatusSummary }
    var geminiHooksInstalled: Bool { hooks.geminiHooksInstalled }
    var isGeminiHookSetupBusy: Bool { hooks.isGeminiHookSetupBusy }
    var geminiHookStatus: GeminiHookInstallationStatus? { hooks.geminiHookStatus }
    var geminiHookStatusTitle: String { hooks.geminiHookStatusTitle }
    var geminiHookStatusSummary: String { hooks.geminiHookStatusSummary }
    var kimiHooksInstalled: Bool { hooks.kimiHooksInstalled }
    var isKimiHookSetupBusy: Bool { hooks.isKimiHookSetupBusy }
    var kimiHookStatus: KimiHookInstallationStatus? { hooks.kimiHookStatus }
    var kimiHookStatusTitle: String { hooks.kimiHookStatusTitle }
    var kimiHookStatusSummary: String { hooks.kimiHookStatusSummary }
    var codexHookStatusTitle: String { hooks.codexHookStatusTitle }
    var codexHookStatusSummary: String { hooks.codexHookStatusSummary }

    /// Mirrors `AgentIntentStore.firstLaunchCompleted`. Onboarding sets this
    /// to true after the user completes (or explicitly skips) the flow;
    /// legacy migration also flips it for users upgrading with existing
    /// hooks.
    var firstLaunchCompleted: Bool {
        get { hooks.intentStore.firstLaunchCompleted }
        set { hooks.intentStore.firstLaunchCompleted = newValue }
    }

    /// True if at least one managed hook is currently present on disk.
    /// Drives the "configure agents" empty-state prompts in the island and
    /// the settings window.
    var hasAnyInstalledAgent: Bool {
        hooks.claudeHooksInstalled
            || hooks.codexHooksInstalled
            || hooks.cursorHooksInstalled
            || hooks.qoderHooksInstalled
            || hooks.qwenCodeHooksInstalled
            || hooks.factoryHooksInstalled
            || hooks.codebuddyHooksInstalled
            || hooks.openCodePluginInstalled
            || hooks.geminiHooksInstalled
            || hooks.kimiHooksInstalled
    }
    var hasAnyAgentConnection: Bool {
        hasAnyInstalledAgent || paseoConnectionState == .connected
    }

    var connectedAgentDisplayNames: [String] {
        installedAgentDisplayNames + (paseoConnectionState == .connected ? ["Paseo"] : [])
    }

    func refreshCodexHookStatus() { hooks.refreshCodexHookStatus() }
    func refreshClaudeHookStatus() { hooks.refreshClaudeHookStatus() }
    func refreshOpenCodePluginStatus() { hooks.refreshOpenCodePluginStatus() }
    func refreshCursorHookStatus() { hooks.refreshCursorHookStatus() }
    func refreshClaudeUsageState() { hooks.refreshClaudeUsageState() }
    func refreshCodexUsageState() { hooks.refreshCodexUsageState() }
    func installCodexHooks() { hooks.installCodexHooks() }
    func uninstallCodexHooks() { hooks.uninstallCodexHooks() }
    func installClaudeHooks() { hooks.installClaudeHooks() }
    func uninstallClaudeHooks() { hooks.uninstallClaudeHooks() }
    func installQoderHooks() { hooks.installQoderHooks() }
    func uninstallQoderHooks() { hooks.uninstallQoderHooks() }
    func installQwenCodeHooks() { hooks.installQwenCodeHooks() }
    func uninstallQwenCodeHooks() { hooks.uninstallQwenCodeHooks() }
    func installFactoryHooks() { hooks.installFactoryHooks() }
    func uninstallFactoryHooks() { hooks.uninstallFactoryHooks() }
    func installCodebuddyHooks() { hooks.installCodebuddyHooks() }
    func uninstallCodebuddyHooks() { hooks.uninstallCodebuddyHooks() }
    func refreshCCForkHookStatuses() { hooks.refreshCCForkHookStatuses() }
    func installOpenCodePlugin() { hooks.installOpenCodePlugin() }
    func uninstallOpenCodePlugin() { hooks.uninstallOpenCodePlugin() }
    func installCursorHooks() { hooks.installCursorHooks() }
    func uninstallCursorHooks() { hooks.uninstallCursorHooks() }
    func refreshGeminiHookStatus() { hooks.refreshGeminiHookStatus() }
    func installGeminiHooks() { hooks.installGeminiHooks() }
    func uninstallGeminiHooks() { hooks.uninstallGeminiHooks() }
    func refreshKimiHookStatus() { hooks.refreshKimiHookStatus() }
    func installKimiHooks() { hooks.installKimiHooks() }
    func uninstallKimiHooks() { hooks.uninstallKimiHooks() }
    func installClaudeUsageBridge() { hooks.installClaudeUsageBridge() }
    func uninstallClaudeUsageBridge() { hooks.uninstallClaudeUsageBridge() }
    func updateClaudeConfigDirectory(to newDirectory: URL?) { hooks.updateClaudeConfigDirectory(to: newDirectory) }
    func runHealthChecks() { hooks.runHealthChecks() }
    func repairHooks() {
        Task { @MainActor in
            await hooks.repairHooksIfNeeded()
        }
    }
    var isBridgeReady = false
    var lastActionMessage = "Waiting for agent hook events..." {
        didSet {
            guard lastActionMessage != oldValue else {
                return
            }

            harnessRuntimeMonitor?.recordLog(lastActionMessage)
        }
    }
    var isResolvingInitialLiveSessions: Bool {
        get { monitoring.isResolvingInitialLiveSessions }
        set {
            guard monitoring.isResolvingInitialLiveSessions != newValue else {
                return
            }
            monitoring.isResolvingInitialLiveSessions = newValue
            // Session visibility depends on this flag while the first process
            // reconcile is still running, so the bucket cache computed under
            // the old value is stale the moment it flips.
            _cachedSessionBuckets = nil
        }
    }
    var overlayDisplayOptions: [OverlayDisplayOption] {
        get { overlay.overlayDisplayOptions }
        set { overlay.overlayDisplayOptions = newValue }
    }
    var overlayPlacementDiagnostics: OverlayPlacementDiagnostics? {
        get { overlay.overlayPlacementDiagnostics }
        set { overlay.overlayPlacementDiagnostics = newValue }
    }
    var showDockIcon: Bool = false {
        didSet {
            guard hasFinishedInit, showDockIcon != oldValue else { return }
            UserDefaults.standard.set(showDockIcon, forKey: Self.showDockIconDefaultsKey)
            NSApp.setActivationPolicy(showDockIcon ? .regular : .accessory)
            if !showDockIcon {
                // macOS does not immediately refresh the Dock when switching to
                // .accessory at runtime. Briefly activating another app forces
                // the Dock to drop the icon.
                NSApp.hide(nil)
                DispatchQueue.main.async {
                    NSApp.unhide(nil)
                }
            }
        }
    }
    var hapticFeedbackEnabled: Bool = false {
        didSet {
            guard hasFinishedInit, hapticFeedbackEnabled != oldValue else { return }
            UserDefaults.standard.set(hapticFeedbackEnabled, forKey: Self.hapticFeedbackEnabledDefaultsKey)
        }
    }
    /// On by default: with the island hidden and no Dock icon, this is the
    /// only way back to Settings. Turning it off is a choice someone has to
    /// make, not a starting condition they can end up in by accident.
    var showsMenuBarIcon: Bool = true {
        didSet {
            guard hasFinishedInit, showsMenuBarIcon != oldValue else { return }
            UserDefaults.standard.set(showsMenuBarIcon, forKey: Self.showsMenuBarIconDefaultsKey)
            onShowsMenuBarIconChanged?(showsMenuBarIcon)
        }
    }
    /// Set by the app delegate once the status item controller exists, so
    /// this model can stay ignorant of `NSStatusItem` and stay testable
    /// without one.
    @ObservationIgnored
    var onShowsMenuBarIconChanged: (@MainActor (Bool) -> Void)?
    var showCodexUsage: Bool = false {
        didSet {
            guard hasFinishedInit, showCodexUsage != oldValue else { return }
            UserDefaults.standard.set(showCodexUsage, forKey: Self.showCodexUsageDefaultsKey)
            if showCodexUsage {
                hooks.startCodexUsageMonitoringIfNeeded()
            } else {
                hooks.stopCodexUsageMonitoring()
            }
        }
    }
    var completionReplyEnabled: Bool = false {
        didSet {
            guard hasFinishedInit, completionReplyEnabled != oldValue else { return }
            UserDefaults.standard.set(completionReplyEnabled, forKey: Self.completionReplyEnabledDefaultsKey)
            refreshOverlayPlacementIfVisible()
        }
    }
    /// Kept as a name the notification path already reads; the value lives in
    /// `settings.behaviour.smartSuppression`, which the general pane edits.
    var suppressFrontmostNotifications: Bool {
        get { settings.behaviour.smartSuppression }
        set { settings.behaviour.smartSuppression = newValue }
    }

    var launchAtLoginEnabled: Bool = false {
        didSet {
            guard !isApplyingLaunchAtLogin, hasFinishedInit, launchAtLoginEnabled != oldValue else { return }
            do {
                try LaunchAtLoginService.shared.setEnabled(launchAtLoginEnabled)
            } catch {
                isApplyingLaunchAtLogin = true
                launchAtLoginEnabled = oldValue
                isApplyingLaunchAtLogin = false
                presentLaunchAtLoginError(error)
            }
        }
    }
    private func presentLaunchAtLoginError(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = lang.t("settings.general.launchAtLogin")
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
    @ObservationIgnored
    private var isApplyingLaunchAtLogin = false
    /// Backed by `settings.sound` so the island's speaker button and the sound
    /// pane are the same switch rather than two that happen to agree.
    var isSoundMuted: Bool {
        get { settings.sound.isMuted }
        set {
            guard newValue != settings.sound.isMuted else { return }
            settings.sound.isMuted = newValue
            lastActionMessage = newValue
                ? "Island sound notifications muted."
                : "Island sound notifications enabled."
        }
    }
    var selectedSoundName: String = NotificationSoundService.defaultSoundName {
        didSet {
            guard !isRestoringSnapshotPreferences, selectedSoundName != oldValue else { return }
            NotificationSoundService.selectedSoundName = selectedSoundName
        }
    }
    var overlayDisplaySelectionID: String {
        get { overlay.overlayDisplaySelectionID }
        set { overlay.selectOverlayDisplay(newValue) }
    }

    // MARK: - Appearance

    var appearanceSettingsProfile: IslandAppearanceDisplayProfile = .topBar {
        didSet {
            guard !isRestoringSnapshotPreferences, appearanceSettingsProfile != oldValue else { return }
            UserDefaults.standard.set(appearanceSettingsProfile.rawValue, forKey: Self.appearanceProfileSettingsDefaultsKey)
        }
    }

    private var notchAppearancePreferences = IslandAppearancePreferences() {
        didSet {
            guard notchAppearancePreferences != oldValue else { return }
            if !isRestoringSnapshotPreferences {
                persistAppearancePreferences(notchAppearancePreferences, for: .notch)
            }
            if activeAppearanceProfile == .notch { appearancePreferencesDidChange(oldValue: oldValue, newValue: notchAppearancePreferences) }
        }
    }

    private var topBarAppearancePreferences = IslandAppearancePreferences() {
        didSet {
            guard topBarAppearancePreferences != oldValue else { return }
            if !isRestoringSnapshotPreferences {
                persistAppearancePreferences(topBarAppearancePreferences, for: .topBar)
            }
            if activeAppearanceProfile == .topBar { appearancePreferencesDidChange(oldValue: oldValue, newValue: topBarAppearancePreferences) }
        }
    }

    /// Runtime profile selected from current overlay placement. External
    /// displays use the top-bar presentation; built-in notch displays keep
    /// notch-aware geometry and their own persisted appearance choices.
    var activeAppearanceProfile: IslandAppearanceDisplayProfile {
        overlayPlacementDiagnostics?.mode == .notch ? .notch : .topBar
    }

    var islandRightSlot: IslandRightSlot {
        get { appearancePreferences(for: activeAppearanceProfile).rightSlot }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.rightSlot = newValue } }
    }

    var islandCenterLabel: IslandCenterLabel {
        get { appearancePreferences(for: activeAppearanceProfile).centerLabel }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.centerLabel = newValue } }
    }

    var islandUsageDisplay: IslandUsageDisplay {
        get { appearancePreferences(for: activeAppearanceProfile).usageDisplay }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.usageDisplay = newValue } }
    }

    var islandSessionStateIndicator: IslandSessionStateIndicator {
        get { appearancePreferences(for: activeAppearanceProfile).sessionStateIndicator }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.sessionStateIndicator = newValue } }
    }

    /// A two-way shorthand over the finer appearance choices.
    var menuBarLayout: MenuBarLayout {
        get { MenuBarLayout.resolved(rightSlot: islandRightSlot, centerLabel: islandCenterLabel) }
        set {
            islandRightSlot = newValue.rightSlot
            islandCenterLabel = newValue.centerLabel
        }
    }

    var islandSessionGroup: IslandSessionGroup {
        get { appearancePreferences(for: activeAppearanceProfile).sessionGroup }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.sessionGroup = newValue } }
    }

    var islandSessionSort: IslandSessionSort {
        get { appearancePreferences(for: activeAppearanceProfile).sessionSort }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.sessionSort = newValue } }
    }

    var completedStaleThreshold: IslandCompletedStaleThreshold {
        get { appearancePreferences(for: activeAppearanceProfile).completedStaleThreshold }
        set { updateAppearancePreferences(for: activeAppearanceProfile) { $0.completedStaleThreshold = newValue } }
    }

    @ObservationIgnored
    var openSettingsWindow: (() -> Void)?

    @ObservationIgnored
    private var hasFinishedInit = false

    func appearancePreferences(for profile: IslandAppearanceDisplayProfile) -> IslandAppearancePreferences {
        switch profile {
        case .notch: notchAppearancePreferences
        case .topBar: topBarAppearancePreferences
        }
    }

    func updateAppearancePreferences(
        for profile: IslandAppearanceDisplayProfile,
        _ update: (inout IslandAppearancePreferences) -> Void
    ) {
        switch profile {
        case .notch:
            update(&notchAppearancePreferences)
        case .topBar:
            update(&topBarAppearancePreferences)
        }
    }

    private func appearancePreferencesDidChange(
        oldValue: IslandAppearancePreferences,
        newValue: IslandAppearancePreferences
    ) {
        if oldValue.sessionGroup != newValue.sessionGroup ||
            oldValue.sessionSort != newValue.sessionSort ||
            oldValue.completedStaleThreshold != newValue.completedStaleThreshold {
            _cachedSessionBuckets = nil
        }
        refreshOverlayPlacementIfVisible()
    }

    private func persistAppearancePreferences(
        _ preferences: IslandAppearancePreferences,
        for profile: IslandAppearanceDisplayProfile
    ) {
        let defaults = UserDefaults.standard
        defaults.set(preferences.rightSlot.rawValue, forKey: Self.appearanceDefaultsKey(profile, "rightSlot"))
        defaults.set(preferences.centerLabel.rawValue, forKey: Self.appearanceDefaultsKey(profile, "centerLabel"))
        defaults.set(preferences.usageDisplay.rawValue, forKey: Self.appearanceDefaultsKey(profile, "usageDisplay"))
        defaults.set(preferences.sessionStateIndicator.rawValue, forKey: Self.appearanceDefaultsKey(profile, "stateIndicator"))
        defaults.set(preferences.sessionGroup.rawValue, forKey: Self.appearanceDefaultsKey(profile, "sessionGroup"))
        defaults.set(preferences.sessionSort.rawValue, forKey: Self.appearanceDefaultsKey(profile, "sessionSort"))
        defaults.set(preferences.completedStaleThreshold.rawValue, forKey: Self.appearanceDefaultsKey(profile, "completedStaleThreshold"))
    }

    // MARK: - mitama feed

    private static let mitamaFeedEnabledKey = "mitama.feed.enabled"

    /// Off by default: the island only starts reading mitama's queue once the
    /// owner of that queue asks it to.
    var mitamaFeedEnabled: Bool = false {
        didSet {
            guard !isRestoringSnapshotPreferences, mitamaFeedEnabled != oldValue else { return }
            UserDefaults.standard.set(mitamaFeedEnabled, forKey: Self.mitamaFeedEnabledKey)
            if mitamaFeedEnabled {
                mitamaFeed.start()
            } else {
                mitamaFeed.stop()
            }
        }
    }

    let mitamaFeed = MitamaFeedCoordinator()

    // MARK: - mitama ecosystem signals

    private static let automationSignalKey = "mitama.signals.automation.enabled"
    private static let jobSignalKey = "mitama.signals.jobs.enabled"
    private static let codexSignalKey = "mitama.signals.codex.enabled"

    /// The island's window onto the rest of mitama: the browser being driven,
    /// the job queue, the Codex gate. On by default — each one costs a local
    /// poll, and the job counts ride the feed's existing query.
    var automationSignalEnabled: Bool = false {
        didSet {
            guard !isRestoringSnapshotPreferences, automationSignalEnabled != oldValue else { return }
            UserDefaults.standard.set(automationSignalEnabled, forKey: Self.automationSignalKey)
            ecosystemSignals.automationEnabled = automationSignalEnabled
        }
    }

    var jobSignalEnabled: Bool = true {
        didSet {
            guard !isRestoringSnapshotPreferences, jobSignalEnabled != oldValue else { return }
            UserDefaults.standard.set(jobSignalEnabled, forKey: Self.jobSignalKey)
            mitamaFeed.jobSummaryEnabled = jobSignalEnabled
        }
    }

    var codexSignalEnabled: Bool = false {
        didSet {
            guard !isRestoringSnapshotPreferences, codexSignalEnabled != oldValue else { return }
            UserDefaults.standard.set(codexSignalEnabled, forKey: Self.codexSignalKey)
            ecosystemSignals.codexEnabled = codexSignalEnabled
        }
    }

    /// Not observed from here — the views read `ecosystemSignals.state`,
    /// which is `@Observable` in its own right. Registering this reference
    /// with the observation machinery only costs the AppModel init, and that
    /// path has a 200ms budget a bridge notification has to fit inside.
    @ObservationIgnored let ecosystemSignals = EcosystemSignalsCoordinator()

    /// Built at startup, but it holds no camera until someone presses the key.
    ///
    /// Deliberately not `lazy`. Declaring it that way — even `@ObservationIgnored`
    /// and never read — made `bridgeNotificationStillPresentsWhenSessionIsNotFrontmost`
    /// fail every time: a bridge notification stopped opening the panel inside
    /// its 200ms budget. The mechanism was never pinned down; what is certain is
    /// that a lazy property in this `@Observable` class costs something on a path
    /// that has none to spare. Eager construction is free here, so it is not
    /// worth understanding further.
    @ObservationIgnored let cameraActivation: CameraActivationSession
    /// ポーズを覚えるための練習場。走っている間、手のジェスチャは島を
    /// 動かさず、ここに名前として積まれるだけになる。
    @ObservationIgnored let gestureRehearsal = CameraGestureRehearsal()
    /// The idle screen and the clock that decides when to show it.
    let ambient = AmbientOverlayController()
    @ObservationIgnored let idle = UserIdleWatcher()
    /// What is coming up, for the closed island's otherwise blank state.
    let calendar = CalendarWatcher()
    /// Who rings meeting-start alerts, as last read from the database; nil until read or when unreadable (then quiet).
    private(set) var meetingAlertOwner: MeetingAlertOwner?
    /// The one countdown/Pomodoro/eye-break the app runs.
    let focusTimer = FocusTimerCoordinator()
    /// What you've recently copied. Off by default — see `ClipboardSettings`.
    let clipboard = ClipboardStore()
    /// Not `private`: `AppModel+Clipboard.swift` wires this in from a
    /// separate file, and `private` in Swift is file-scoped rather than
    /// type-scoped.
    @ObservationIgnored let pasteboardWatcher = PasteboardWatcher()
    /// What's playing right now, read through the MediaRemote adapter.
    let nowPlaying = NowPlayingCoordinator()
    /// Answers volume/brightness/keyboard-backlight keys with the island's
    /// own gauge instead of macOS's built-in on-screen display, when
    /// `settings.hud.replacesSystem` is on.
    let systemHUD = SystemHUDCoordinator()
    /// The current state of the Raphael desktop companion, or nil if unavailable.
    var raphaelStatus: RaphaelStatus?

    /// Holds no microphone until the key is pressed with a card waiting.
    @ObservationIgnored let voiceAnswer: VoiceCommandSession

    /// The standing microphone. Off unless `settings.ambientListen.isEnabled`,
    /// and it writes to disk only — nothing is recognised or sent from here.
    @ObservationIgnored let earshot: AmbientListenSession

    /// Meeting auto-capture. Separate from earshot, which pauses during calls:
    /// this records them, into their own folder, and hands them to mitama-os.
    /// It observes itself, so views reading `meetingCapture.phase` update.
    @ObservationIgnored let meetingCapture: MeetingCaptureCoordinator
    /// The live signal source behind `meetingCapture`; the calendar is wired
    /// into it at launch.
    @ObservationIgnored let meetingSignals: SystemMeetingSignalSource

    /// The one sentence the island is currently showing the user.
    ///
    /// The camera and the microphone explain themselves here — refused
    /// permission, nothing heard, words that made no sense. Before this existed
    /// those sentences went only to the harness log, which meant every failure
    /// looked identical from the outside: nothing happened.
    private(set) var notice: IslandNotice?

    @ObservationIgnored private var noticeExpiry: Task<Void, Never>?
    /// True when the island was closed and a notice opened it, so it can be put
    /// back the way it was found.
    @ObservationIgnored private var noticeOpenedTheIsland = false

    @ObservationIgnored private var resignObserver: (any NSObjectProtocol)?

    @ObservationIgnored private var motionObserver: (any NSObjectProtocol)?

    /// Bumped whenever the system's Reduce Motion setting changes, so a
    /// `.animation(_, value:)` that folds this in re-evaluates immediately
    /// instead of waiting for the next unrelated state change to notice.
    private(set) var motionRevision: Int = 0

    private static let voiceLogger = Logger(subsystem: "com.mitama.island", category: "voice")

    /// What you put down in the island on the way somewhere else.
    // Interactive harness drops must stay out of the daily shelf. Reuse its
    // existing injectable directory; normal launches keep the usual location.
    @ObservationIgnored let shelf = ShelfStore(directory: HarnessLaunchConfiguration().scenario == nil ? nil :
        (HarnessLaunchConfiguration().artifactDirectoryURL ?? FileManager.default.temporaryDirectory.appendingPathComponent("island-harness-\(UUID().uuidString)"))
            .appendingPathComponent("shelf"))
    /// Saved interruption points for quick resume without losing context.
    @ObservationIgnored let focusCardStore = ResumeCardStore()
    /// What the store holds, in a form a view can read without awaiting.
    /// The store is an actor — the island draws on the main thread and cannot
    /// wait on it, so every operation writes its result back here.
    var focusCard = FocusCardState()
    /// Debug/harness only: shows the shelf's chips without needing a real
    /// hover, so a scenario can put items on screen for a screenshot.
    var debugShelfBadgeForcedExpanded = false
    /// Debug/harness only: forces the closed island into the non-notched
    /// (floating capsule) layout regardless of what the real display
    /// reports, so a scenario can capture that layout on any machine.
    var debugForcesExternalLayout = false
    /// Debug/harness only: the closed pill's own last-rendered size, measured
    /// from SwiftUI rather than read off the window frame — the window is
    /// always kept at its opened size, so `NSWindow.frame` never reflects the
    /// closed capsule's real dimensions. `IslandPanelView` writes this.
    var debugClosedPillSize: CGSize = .zero
    @ObservationIgnored private let shelfExpiryTimerBox = RepeatingTimerBox()

    /// Reads the battery, the heat and the lid. Holds the camera to account.
    @ObservationIgnored let power = PowerMonitor()
    @ObservationIgnored let keepAwake = KeepAwakeController()
    @ObservationIgnored let lidSleep = LidSleepController()
    @ObservationIgnored var alwaysOnSuspended = false
    @ObservationIgnored var isStoppingKeepAwake = false
    @ObservationIgnored let keepAwakeTimer = RepeatingTimerBox()
    /// The last thing power said no to, so the sentence is said once rather
    /// than on every card that arrives.
    @ObservationIgnored private var lastPowerRefusal: CameraPowerPolicy.Refusal?
    /// A spoken approval waiting to be said a second time.
    @ObservationIgnored private var voiceApprovalPending: VoiceApprovalGate.Pending?

    /// The login sequence. Nothing exists until the key is pressed.
    @ObservationIgnored let linkstart = LinkstartOverlayController()

    @ObservationIgnored private let mitamaOSWindow = MitamaOSWindowController()

    /// Opens the native mitama app (one mitama, 2026-11-24). Falls back to the
    /// embedded web window when the app is missing or `mitamaOS.useWebWindow` is on.
    func openMitamaHub(path: String = "/") {
        let forceWeb = UserDefaults.standard.bool(forKey: "mitamaOS.useWebWindow")
        guard !forceWeb,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MitamaAppLink.bundleIdentifier)
        else {
            mitamaOSWindow.show(path: path)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([MitamaAppLink.url(path: path)], withApplicationAt: appURL, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in self?.mitamaOSWindow.show(path: path) }
        }
    }

    var mitamaCompanionState: MitamaCompanionState? { runningMitamaCompanion?.state }

    private var runningMitamaCompanion: (state: MitamaCompanionState, application: NSRunningApplication)? {
        let url = AmbientListenSession.defaultDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("island-state.json")
        guard let snapshot = MitamaCompanionState.read(from: url),
              let application = NSRunningApplication(processIdentifier: snapshot.state.pid),
              !application.isTerminated,
              MitamaCompanionState.matchesRunningApp(bundleID: application.bundleIdentifier,
                  launchedAt: application.launchDate, modifiedAt: snapshot.modifiedAt)
        else { return nil }
        return (snapshot.state, application)
    }

    func openFirstMitamaDecision() {
        guard let companion = runningMitamaCompanion, companion.state.hasDecision else { return }
        openMitamaCompanionLink(MitamaAppLink.menuDecisionURL, application: companion.application)
    }

    func stopMitamaCompanionRecording(_ snapshot: MitamaCompanionState) {
        guard let socket = snapshot.recordingStopSocket,
              let current = runningMitamaCompanion?.state,
              current.pid == snapshot.pid, current.recordingStopSocket == socket else { return }
        let requirement = Self.mitamaCompanionRequirement
        Task {
            let stopped = await Task.detached { MitamaStopSocket.request(name: socket, requirement: requirement) }.value
            if !stopped { present(notice: lang.t("island.header.mitamaCompanionActionFailed")) }
        }
    }

    private static var mitamaCompanionRequirement: String {
        macAppRequirement
            ?? #"anchor apple generic and identifier "app.mitama.os.mac" and certificate leaf[subject.OU] = "26QCY83B5A""#
    }

    private func openMitamaCompanionLink(_ url: URL, application: NSRunningApplication) {
        let errorKey = "island.header.mitamaCompanionActionFailed"
        let requirement = Self.mitamaCompanionRequirement
        guard let appURL = RecipientAppCheck.verified(application.bundleURL,
            bundleID: MitamaAppLink.bundleIdentifier, requirement: requirement) else {
            present(notice: lang.t(errorKey))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self else { return }
                self.present(notice: self.lang.t(errorKey))
            }
        }
    }

    private var mitamaRecordingAppURL: URL? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MitamaAppLink.bundleIdentifier),
              let types = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]],
              types.contains(where: { ($0["CFBundleURLSchemes"] as? [String])?.contains(MitamaAppLink.menuScheme) == true })
        else { return nil }
        return url
    }

    /// Header mic: stop the current recording, or open recording details in mitama.
    func toggleHeaderRecording() {
        let recordingAppURL = mitamaRecordingAppURL
        switch IslandHeaderRecording.action(
            ambientListenEnabled: settings.ambientListen.isEnabled,
            mitamaAppInstalled: recordingAppURL != nil
        ) {
        case .stop:
            settings.ambientListen.markLocalListenChange()
            settings.ambientListen.isEnabled = false
            earshot.settingsChanged()
        case .showMitamaGuidance:
            present(notice: lang.t("island.header.openMitamaRecordingFailed"))
        case .toggleOnMitama:
            if let snapshot = mitamaCompanionState, snapshot.canStopRecording {
                stopMitamaCompanionRecording(snapshot)
            } else if let recordingAppURL {
                openMitamaRecording(MitamaAppLink.recordDetailsURL, at: recordingAppURL)
            }
        }
    }

    func openHeaderRecordingDetails() {
        guard let appURL = mitamaRecordingAppURL else {
            present(notice: lang.t("island.header.openMitamaRecordingFailed"))
            return
        }
        openMitamaRecording(MitamaAppLink.recordDetailsURL, at: appURL)
    }

    private func openMitamaRecording(_ url: URL, at appURL: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self else { return }
                self.present(notice: self.lang.t("island.header.openMitamaRecordingFailed"))
            }
        }
    }

    /// Agent sessions and hours mitama has counted since Monday.
    ///
    /// The week starts where mitama's own weekly report starts, or the island
    /// would show a different "this week" than the report it is meant to
    /// preview.
    func mitamaWeekSoFar() async -> (sessions: Int, seconds: Int)? {
        guard let workLog = mitamaFeed.workLog else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        let start = calendar.dateInterval(of: .weekOfYear, for: .now)?.start ?? .now
        return await workLog.weekSoFar(since: start)
    }

    /// The agents mitama will accept work for right now, for the handoff picker.
    ///
    /// A month back: long enough to include the ones that only run weekly,
    /// short enough to drop an agent that has been retired since.
    func mitamaAgents() async -> [MitamaAgent] {
        guard let workLog = mitamaFeed.workLog else { return [] }
        return await workLog.activeAgents(since: .now.addingTimeInterval(-30 * 24 * 60 * 60))
    }

    /// Hands a piece of work to mitama the way a spoken request goes: the signed-in Mac app on this machine, or the Hub.
    /// The island holds no owner login, so it never writes the job queue itself (v305). True when something was opened.
    func handToMitama(_ submission: IslandJobSubmission) async -> Bool {
        switch handOffVoice(utteranceID: submission.id, text: submission.objective) {
        case .mac, .hub: true
        case .tooLong, .empty: false
        }
    }

    /// The Mac app's code requirement for the voice hand-off (bundle id `app.mitama.os.mac`). It comes from Info.plist
    /// (`MitamaMacAppRequirement`); with none set the Mac path is never used and the Hub gets the request (fail closed).
    private static var macAppRequirement: String? { Bundle.main.object(forInfoDictionaryKey: "MitamaMacAppRequirement") as? String }

    nonisolated static let handoffStore = PendingHandoffStore()

    /// Hands a spoken request over. The utterance id was minted when recognition started and is kept until the
    /// receipt is confirmed, so a resend is the same request. It opens the Mac app only after its bundle id and
    /// signature were checked (`open(_:withApplicationAt:)` names that app), otherwise the Hub.
    /// The caller shows the result: `.tooLong` and `.empty` mean nothing was opened and the owner must be told.
    @discardableResult
    func handOffVoice(utteranceID: String, text: String) -> VoiceHandoff.Plan {
        guard let pending = Self.handoffStore.begin(utteranceID: utteranceID, text: text) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines).count > VoiceHandoff.maxTextLength ? .tooLong(length: text.count) : .empty
        }
        let probe = URL(string: "\(VoiceHandoff.macScheme)://request")
        let candidate = probe.flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
        let app = RecipientAppCheck.verified(candidate, bundleID: "app.mitama.os.mac", requirement: Self.macAppRequirement)
        let plan = VoiceHandoff.plan(pending, macAppVerified: app != nil)
        switch plan {
        case .mac(let url):
            if let app { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) }
        case .hub(let url): NSWorkspace.shared.open(url)
        case .tooLong, .empty: break
        }
        return plan
    }

    // MARK: - Watch Notification

    private static let watchNotificationEnabledKey = "watch.notification.enabled"

    @ObservationIgnored private var isRestoringSnapshotPreferences = false

    var watchNotificationEnabled: Bool = false {
        didSet {
            guard !isRestoringSnapshotPreferences, watchNotificationEnabled != oldValue else { return }
            UserDefaults.standard.set(watchNotificationEnabled, forKey: Self.watchNotificationEnabledKey)
            if watchNotificationEnabled {
                startWatchRelay()
            } else {
                stopWatchRelay()
            }
        }
    }

    @ObservationIgnored
    private(set) var watchRelay: WatchNotificationRelay?

    // MARK: - iPhone answers via mitama

    private static let remoteAnswerEnabledKey = "mitama.remoteAnswer.enabled"

    /// Mirrors permission / question prompts to mitama so they can be answered
    /// from the iPhone. Default ON; OFF sends nothing at all.
    var remoteAnswerEnabled: Bool = true {
        didSet {
            guard remoteAnswerEnabled != oldValue else { return }
            if !isRestoringSnapshotPreferences {
                UserDefaults.standard.set(remoteAnswerEnabled, forKey: Self.remoteAnswerEnabledKey)
            }
            remoteRelay.isEnabled = remoteAnswerEnabled && hasStarted
        }
    }

    @ObservationIgnored
    let remoteRelay = MitamaRemoteRelay()

    /// Same resolution path as the Watch relay: an answer from elsewhere is applied exactly as a local tap.
    private func setupRemoteRelayCallbacks() {
        remoteRelay.isWaiting = { [weak self] id in
            guard let self, let session = self.state.session(id: id) else { return false }
            return session.phase == .waitingForAnswer && session.isTrackedLiveSession
                && self.paseoSubmittedAnswer(for: id, promptID: session.questionPrompt?.id) == nil
        }
        remoteRelay.isCurrent = { [weak self] sessionID, requestID in
            guard let self, let session = self.state.session(id: sessionID),
                  let id = UUID(uuidString: requestID),
                  session.permissionRequest?.id == id || session.questionPrompt?.id == id else { return false }
            return self.paseoSubmittedAnswer(for: sessionID, promptID: id) == nil
        }
        // Applied only if that exact prompt is still the one waiting: a late answer
        // must not land on a newer prompt in the same session.
        remoteRelay.onResolvePermission = { [weak self] sessionID, requestID, approved in
            Task { @MainActor [weak self] in
                guard let self,
                      self.state.session(id: sessionID)?.permissionRequest?.id.uuidString == requestID else { return }
                self.approvePermission(for: sessionID, approved: approved)
            }
        }
        remoteRelay.onAnswerQuestion = { [weak self] sessionID, requestID, answer in
            Task { @MainActor [weak self] in
                guard let self,
                      self.state.session(id: sessionID)?.questionPrompt?.id.uuidString == requestID else { return }
                self.answerQuestion(for: sessionID, answer: QuestionPromptResponse(answer: answer))
            }
        }
    }

    /// Current pairing code for display in the settings UI.
    var watchPairingCode: String {
        watchRelay?.endpoint.currentCode() ?? "----"
    }

    /// Number of currently connected iPhone SSE clients.
    var watchConnectedDevices: Int {
        // Placeholder — endpoint doesn't expose count yet
        0
    }

    private func startWatchRelay() {
        guard watchRelay == nil else { return }
        let relay = WatchNotificationRelay()
        setupWatchRelayCallbacks(relay)
        relay.start()
        self.watchRelay = relay
        mitamaFeed.watchRelay = relay
    }

    /// Wire up resolution callbacks so Watch/iPhone actions flow back to the bridge.
    private func setupWatchRelayCallbacks(_ relay: WatchNotificationRelay) {
        relay.onResolvePermission = { [weak self] sessionID, approved in
            Task { @MainActor [weak self] in
                self?.approvePermission(for: sessionID, approved: approved)
            }
        }

        relay.onAnswerQuestion = { [weak self] sessionID, answer in
            Task { @MainActor [weak self] in
                self?.answerQuestion(
                    for: sessionID,
                    answer: QuestionPromptResponse(answer: answer)
                )
            }
        }

        relay.endpoint.activeSessionCountProvider = { [weak self] in
            // Safe to call from any queue — reads a snapshot count.
            guard let self else { return 0 }
            return MainActor.assumeIsolated {
                self.islandListSessions.count
            }
        }
    }

    private func stopWatchRelay() {
        watchRelay?.stop()
        watchRelay = nil
        mitamaFeed.watchRelay = nil
    }

    var ignoresPointerExitDuringHarness = false
    var disablesOverlayEventMonitoringDuringHarness = false
    var allowsInteractiveOverlayDuringHarness = false

    /// When the switcher's selection sound last played. A finger reading or a
    /// held arrow key can move the selection far faster than 80ms per row —
    /// this keeps the chime from turning into a buzz.
    @ObservationIgnored
    private var lastSelectionSoundAt = Date.distantPast

    private func playSelectionSound() {
        let now = Date()
        guard now.timeIntervalSince(lastSelectionSoundAt) >= 0.08 else { return }
        lastSelectionSoundAt = now
        NotificationSoundService.play(.selection, settings: settings.sound)
    }

    @ObservationIgnored
    private var bridgeTask: Task<Void, Never>?

    @ObservationIgnored
    private var bridgeReconnectTask: Task<Void, Never>?

    @ObservationIgnored
    private var hasStarted = false

    @ObservationIgnored
    private let bridgeServer = BridgeServer()
    private let hookAnswerSender: (@Sendable (BridgeCommand) async throws -> BridgeResponse?)?

    @ObservationIgnored
    private var bridgeClient = LocalBridgeClient()

    @ObservationIgnored
    private let terminalJumpAction: @Sendable (JumpTarget) throws -> String

    @ObservationIgnored
    private let isNotificationSessionAlreadyFrontmost: @Sendable (AgentSession) async -> Bool


    @ObservationIgnored
    var harnessRuntimeMonitor: HarnessRuntimeMonitor? {
        didSet {
            overlay.harnessRuntimeMonitor = harnessRuntimeMonitor
        }
    }


    @ObservationIgnored
    private var jumpTask: Task<Void, Never>?

    @ObservationIgnored
    private var notificationPresentationTask: Task<Void, Never>?

    private static func appearanceDefaultsKey(_ profile: IslandAppearanceDisplayProfile, _ name: String) -> String {
        "appearance.island.v8.\(profile.rawValue).\(name)"
    }

    private static func loadAppearancePreferences(for profile: IslandAppearanceDisplayProfile) -> IslandAppearancePreferences {
        let defaults = UserDefaults.standard
        return IslandAppearancePreferences(
            rightSlot: IslandRightSlot(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "rightSlot"))
                    ?? defaults.string(forKey: islandRightSlotDefaultsKey)
                    ?? ""
            ) ?? .count,
            centerLabel: IslandCenterLabel(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "centerLabel"))
                    ?? defaults.string(forKey: islandCenterLabelDefaultsKey)
                    ?? ""
            ) ?? .agentAction,
            usageDisplay: IslandUsageDisplay(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "usageDisplay"))
                    ?? ""
            ) ?? .compact,
            sessionStateIndicator: IslandSessionStateIndicator(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "stateIndicator"))
                    ?? defaults.string(forKey: legacyIslandSessionStateIndicatorDefaultsKey)
                    ?? ""
            ) ?? .animatedDot,
            sessionGroup: IslandSessionGroup(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "sessionGroup"))
                    ?? defaults.string(forKey: legacyIslandSessionGroupDefaultsKey)
                    ?? ""
            ) ?? .none,
            sessionSort: IslandSessionSort(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "sessionSort"))
                    ?? defaults.string(forKey: legacyIslandSessionSortDefaultsKey)
                    ?? ""
            ) ?? .attention,
            completedStaleThreshold: IslandCompletedStaleThreshold(
                rawValue: defaults.string(forKey: appearanceDefaultsKey(profile, "completedStaleThreshold"))
                    ?? defaults.string(forKey: legacyCompletedStaleThresholdDefaultsKey)
                    ?? ""
            ) ?? .fiveMinutes
        )
    }

    init(
        terminalJumpAction: @escaping @Sendable (JumpTarget) throws -> String = { target in
            try TerminalJumpService().jump(to: target)
        },
        isNotificationSessionAlreadyFrontmost: @escaping @Sendable (AgentSession) async -> Bool = { session in
            await ForegroundTerminalSessionProbe().matches(session: session)
        },
        settings: SettingsStore = .shared,
        quietScenes: QuietSceneMonitor = QuietSceneMonitor(),
        paseoQuestions: PaseoQuestionCoordinator = PaseoQuestionCoordinator(),
        discovery: SessionDiscoveryCoordinator = SessionDiscoveryCoordinator(),
        hookAnswerSender: (@Sendable (BridgeCommand) async throws -> BridgeResponse?)? = nil
    ) {
        let harnessConfiguration = HarnessLaunchConfiguration()
        self.hookAnswerSender = hookAnswerSender
        self.discovery = discovery
        self.quietScenes = quietScenes
        self.paseoQuestions = paseoQuestions
        self.terminalJumpAction = terminalJumpAction
        self.isNotificationSessionAlreadyFrontmost = isNotificationSessionAlreadyFrontmost
        self.settings = settings
        self.overlay = OverlayUICoordinator(settings: settings)
        self.cameraActivation = CameraActivationSession(settings: settings.cameraGesture)
        self.voiceAnswer = VoiceCommandSession(settings: settings.voiceCommand)
        let earshot = AmbientListenSession(settings: settings.ambientListen)
        self.earshot = earshot
        let meetingSignals = SystemMeetingSignalSource()
        self.meetingSignals = meetingSignals
        let meetingCapture = MeetingCaptureCoordinator(
            settings: settings.meetingCapture,
            source: meetingSignals,
            makeRecorder: { ScreenCaptureMeetingRecorder() },
            otherRecordingActive: { [weak earshot] in earshot?.isCapturing ?? false }
        )
        self.meetingCapture = meetingCapture
        // Earshot and meeting capture never record at the same time: whichever
        // starts first holds the microphone, and the other waits.
        earshot.meetingRecordingActive = { [weak meetingCapture] in meetingCapture?.phase.isRecording ?? false }
        UserDefaults.standard.register(defaults: [
            // Off. The island is the app; a Dock icon and an entry in the
            // application switcher make the settings window read as a second
            // application that opened alongside it. Anyone who wants the icon
            // can turn it on in General.
            Self.showDockIconDefaultsKey: false,
            Self.hapticFeedbackEnabledDefaultsKey: false,
            Self.completionReplyEnabledDefaultsKey: false,
            Self.showsMenuBarIconDefaultsKey: true,
        ])
        isRestoringSnapshotPreferences = harnessConfiguration.isNoninteractiveSnapshot
        selectedSoundName = NotificationSoundService.selectedSoundName
        showDockIcon = UserDefaults.standard.bool(forKey: Self.showDockIconDefaultsKey)
        hapticFeedbackEnabled = UserDefaults.standard.bool(forKey: Self.hapticFeedbackEnabledDefaultsKey)
        showsMenuBarIcon = UserDefaults.standard.bool(forKey: Self.showsMenuBarIconDefaultsKey)
        if UserDefaults.standard.object(forKey: Self.showCodexUsageDefaultsKey) != nil {
            showCodexUsage = UserDefaults.standard.bool(forKey: Self.showCodexUsageDefaultsKey)
        } else {
            showCodexUsage = FileManager.default.fileExists(
                atPath: CodexRolloutDiscovery.defaultRootURL.path
            )
        }
        completionReplyEnabled = UserDefaults.standard.bool(forKey: Self.completionReplyEnabledDefaultsKey)
        launchAtLoginEnabled = LaunchAtLoginService.shared.isEnabled
        // An island that only appears when you remember to start it is not a
        // status surface. Register at login on first run of an installed copy;
        // after that the stored answer wins, so turning it off stays off.
        if !launchAtLoginEnabled,
           UserDefaults.standard.object(forKey: Self.launchAtLoginPromptedDefaultsKey) == nil,
           Bundle.main.bundleURL.path.hasPrefix("/Applications/") {
            UserDefaults.standard.set(true, forKey: Self.launchAtLoginPromptedDefaultsKey)
            if (try? LaunchAtLoginService.shared.setEnabled(true)) != nil {
                launchAtLoginEnabled = LaunchAtLoginService.shared.isEnabled
            }
        }
        appearanceSettingsProfile = IslandAppearanceDisplayProfile(
            rawValue: UserDefaults.standard.string(forKey: Self.appearanceProfileSettingsDefaultsKey) ?? ""
        ) ?? .topBar
        notchAppearancePreferences = Self.loadAppearancePreferences(for: .notch)
        topBarAppearancePreferences = Self.loadAppearancePreferences(for: .topBar)
        mitamaFeedEnabled = UserDefaults.standard.bool(forKey: Self.mitamaFeedEnabledKey)
        // Default ON: `bool(forKey:)` answers false for a key nobody has
        // written yet, so the absence of the key has to be asked about first.
        let defaults = UserDefaults.standard
        automationSignalEnabled = defaults.bool(forKey: Self.automationSignalKey)
        jobSignalEnabled = defaults.object(forKey: Self.jobSignalKey) as? Bool ?? true
        codexSignalEnabled = defaults.bool(forKey: Self.codexSignalKey)
        mitamaFeed.jobSummaryEnabled = jobSignalEnabled
        if !harnessConfiguration.isNoninteractiveSnapshot {
            ecosystemSignals.automationEnabled = automationSignalEnabled
            ecosystemSignals.codexEnabled = codexSignalEnabled
            ecosystemSignals.start()
        }
        mitamaFeed.onJobCompleted = { [weak self] completion in
            self?.presentJobCompletedPeek(completion)
        }
        if mitamaFeedEnabled && !harnessConfiguration.isNoninteractiveSnapshot {
            mitamaFeed.start()
        }
        watchNotificationEnabled = UserDefaults.standard.bool(forKey: Self.watchNotificationEnabledKey)
        if watchNotificationEnabled && !harnessConfiguration.isNoninteractiveSnapshot {
            startWatchRelay()
        }
        // Default ON, so the missing key has to be asked about first.
        remoteAnswerEnabled = defaults.object(forKey: Self.remoteAnswerEnabledKey) as? Bool ?? true
        isRestoringSnapshotPreferences = false
        setupRemoteRelayCallbacks()

        // Wired regardless of the setting below: the callback itself checks
        // `alertsWhenEventStarts` before doing anything, and the watcher only
        // ever calls it while it's actually running.
        if !harnessConfiguration.isNoninteractiveSnapshot {
            Task { @MainActor in
                await refreshMeetingAlertOwner()
                // Re-read every few minutes so a cut-over to the new app is noticed without a restart.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(300))
                    await refreshMeetingAlertOwner()
                }
            }
        }
        calendar.onEventStarted = { [weak self] current in
            self?.handleCalendarEventStarted(current)
        }

        // Never prompts: if access was granted before, this picks it back up;
        // if it was not, the setting is the only place that asks.
        if !harnessConfiguration.isNoninteractiveSnapshot && settings.display.showsNextEvent {
            calendar.start()
        }

        if harnessConfiguration.isNoninteractiveSnapshot {
            configureAmbientBoard(refreshVideos: false)
        } else {
            startAmbientBoardIfEnabled()
        }
        configureFocusTimer(startAutomatically: !harnessConfiguration.isNoninteractiveSnapshot)
        if !harnessConfiguration.isNoninteractiveSnapshot {
            configureClipboard()
        }
        configureNowPlaying(startAutomatically: !harnessConfiguration.isNoninteractiveSnapshot)
        configureSystemHUD()

        quietScenes.onSceneChanged = { [weak self] _ in self?.applyDesktopCover() }
        if !harnessConfiguration.isNoninteractiveSnapshot {
            quietScenes.start()
        }
        screenLockWatcher.onLocked = { [weak self] in
            // The poll that backs `quietScenes` runs every 5s; a lock is
            // worth knowing about the moment it happens rather than waiting
            // out that lag.
            self?.quietScenes.refresh()
        }
        screenLockWatcher.onUnlocked = { [weak self] in
            self?.presentLockScanGreeting()
        }
        if !harnessConfiguration.isNoninteractiveSnapshot {
            screenLockWatcher.start()
        }
        jarvisSummonWatcher.onSummon = { [weak self] summon in self?.presentJarvisSummon(summon) }
        if !harnessConfiguration.isNoninteractiveSnapshot {
            jarvisSummonWatcher.start()
        }
        startIdleSessionCleanup()
        shelf.expiryProvider = { [weak self] in self?.shelfExpiresAfter.ttl }
        if !harnessConfiguration.isNoninteractiveSnapshot {
            startShelfExpiryPruning()
        }

        // Load Resume Cards from disk on startup.
        //
        // Skipped under a harness scenario: the fixture is written straight
        // into `focusCard`, and this task would land a moment later and
        // replace it with whatever the real machine happens to hold — which,
        // on a clean runner, is nothing. The clipboard fixture avoids the same
        // race by never going through its store either.
        if harnessConfiguration.scenario == nil {
            Task { @MainActor in
                do {
                    try await focusCardStore.load()
                    await refreshFocusCard()
                } catch {
                    Logger(subsystem: "com.mitama.island", category: "focus-card")
                        .error("Failed to load Resume Cards: \(error, privacy: .public)")
                }
            }
        }

        hooks.onUsageSnapshotChanged = { [weak self] in
            self?.checkUsageThreshold()
        }

        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor in
                self?.motionRevision &+= 1
            }
        }

        overlay.appModel = self
        overlay.restoreDisplayPreference()
        overlay.startObservingDisplayChanges()
        overlay.onStatusMessage = { [weak self] message in
            self?.lastActionMessage = message
        }
        overlay.activeIslandCardSessionAccessor = { [weak self] in
            self?.activeIslandCardSession
        }
        overlay.isSoundMutedAccessor = { [weak self] in
            self?.isSoundMuted ?? false
        }
        overlay.ignoresPointerExitAccessor = { [weak self] in
            self?.ignoresPointerExitDuringHarness ?? false
        }
        settings.notificationFilters.onRulesChanged = { [weak self] in
            self?._cachedSessionBuckets = nil
        }
        overlay.hasLiveSessionAccessor = { [weak self] in
            guard let self else { return true }
            return !self.surfacedSessions.isEmpty
        }

        hooks.onStatusMessage = { [weak self] message in
            self?.lastActionMessage = message
        }

        discovery.syntheticClaudeSessionPrefix = Self.syntheticClaudeSessionPrefix
        discovery.onStatusMessage = { [weak self] message in
            self?.lastActionMessage = message
        }
        discovery.stateAccessor = { [weak self] in self?.state ?? SessionState() }
        discovery.stateUpdater = { [weak self] in self?.state = $0 }
        discovery.onStateChanged = { [weak self] in
            self?.synchronizeSelection()
            self?.refreshOverlayPlacementIfVisible()
        }
        discovery.onAgentEvent = { [weak self] event in
            self?.applyTrackedEvent(
                event,
                updateLastActionMessage: false,
                ingress: .rollout
            )
        }

        discovery.codexRolloutWatcher.eventHandler = { [weak self] event in
            Task { @MainActor [weak self] in
                self?.applyTrackedEvent(
                    event,
                    updateLastActionMessage: false,
                    ingress: .rollout
                )
            }
        }

        codexAppServer.onEvent = { [weak self] event in
            self?.applyTrackedEvent(event, ingress: .bridge)
        }
        codexAppServer.onStatusMessage = { [weak self] message in
            self?.lastActionMessage = message
        }
        codexAppServer.isSessionTracked = { [weak self] id in
            self?.state.session(id: id) != nil
        }

        monitoring.syntheticClaudeSessionPrefix = Self.syntheticClaudeSessionPrefix
        monitoring.stateAccessor = { [weak self] in self?.state ?? SessionState() }
        monitoring.stateUpdater = { [weak self] in self?.state = $0 }
        monitoring.onSessionsReconciled = { [weak self] in
            self?.synchronizeSelection()
            self?.refreshOverlayPlacementIfVisible()
        }
        monitoring.onPersistenceNeeded = { [weak self] in
            self?.discovery.scheduleCodexSessionPersistence()
            self?.discovery.scheduleClaudeSessionPersistence()
            self?.discovery.scheduleOpenCodeSessionPersistence()
            self?.discovery.scheduleCursorSessionPersistence()
        }
        monitoring.onCodexAppRunningChanged = { [weak self] isRunning in
            guard let self else { return }
            if isRunning {
                self.codexAppServer.ensureConnected()
            } else {
                self.codexAppServer.disconnect()
            }
        }
        monitoring.onCodexAppMaintenanceTick = { [weak self] in
            self?.discovery.maintainCodexAppSessionsIfNeeded()
        }
        refreshOverlayDisplayConfiguration()
        hasFinishedInit = true
    }

    var sessions: [AgentSession] {
        state.sessions
    }

    var allSessions: [AgentSession] {
        state.sessions
    }

    /// Measured by SwiftUI GeometryReader in notification mode. Used by panel controller for sizing.
    /// Uses a tolerance of 2pt to avoid infinite layout loops caused by floating-point jitter
    /// in GeometryReader measurements across consecutive layout passes.
    var measuredNotificationContentHeight: CGFloat = 0 {
        didSet {
            let delta = abs(measuredNotificationContentHeight - oldValue)
            if delta >= 2, measuredNotificationContentHeight > 0 {
                overlay.refreshOverlayPlacementIfVisible()
            }
        }
    }

    /// Measured by SwiftUI GeometryReader on the opened surface's content
    /// area (below the notch header row), covering every opened surface —
    /// not just notification mode. `OverlayPanelController` uses it to size
    /// the hit-test rectangle to what is actually on screen instead of the
    /// height estimate alone.
    ///
    /// Deliberately has no side effects: unlike
    /// `measuredNotificationContentHeight`, writing this must never move the
    /// panel frame, or the window would jump mid-spring. The panel's actual
    /// size still comes from the height estimates (see `IslandChromeMetrics`
    /// and `OverlayPanelController`'s `...Height`/`...ContentHeight` helpers).
    /// The 2pt write tolerance lives at the call site in `IslandPanelView`,
    /// mirroring `measuredNotificationContentHeight`'s tolerance above.
    var openedSurfaceMeasuredHeight: CGFloat = 0

    var surfacedSessions: [AgentSession] {
        sessionBuckets.primary
    }

    var recentSessions: [AgentSession] {
        sessionBuckets.overflow
    }

    var islandListSessions: [AgentSession] {
        islandSessionSections.flatMap(\.sessions)
    }

    /// Drops the rows that render grey.
    ///
    /// A finished session nobody is waiting on was still listed, just dimmed — a
    /// thirteen-hour-old row for a directory that no longer means anything. The
    /// island answers "what is happening now", and a greyed row answers a
    /// question it is not asking.
    ///
    /// Uses the same two conditions the row itself uses to go grey, so the list
    /// and the row can never disagree about what counts as quiet.
    ///
    /// Never empties a list that had rows: turning a populated list into an empty
    /// one would read as the app having lost track. (A session that is already
    /// too old to reach this point was never listed to begin with — that is the
    /// bucketing above, not this.)
    private func hidingIdleSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        guard settings.display.hideIdleSessions else { return sessions }
        let now = Date.now
        let threshold = completedStaleThreshold.seconds
        // A Paseo conversation stays open in Paseo until it is closed or
        // archived, so an idle one is still something the user has open — it
        // only reaches this list while its process is alive.
        let live = sessions.filter { session in
            session.jumpTarget?.terminalApp == "Paseo"
                || (session.islandPresence(at: now) != .inactive
                    && !session.isStaleCompletedForIsland(at: now, threshold: threshold))
        }
        return live.isEmpty ? sessions : live
    }

    /// Every session the island shows, in no particular order.
    ///
    /// The single source for both the list and the counts. Two derivations of
    /// "what is on the island" is how the badge and the rows came to disagree.
    var islandVisibleSessions: [AgentSession] {
        // Live rows plus anything the registry restored but discovery has not
        // confirmed yet, so a relaunch does not blank the list.
        hidingIdleSessions(surfacedSessions + sessionBuckets.restored)
    }

    var islandSessionSections: [IslandSessionSection] {
        // Live rows plus anything the registry restored but discovery has not
        // confirmed yet, so a relaunch does not blank the list.
        let sessions = sortIslandSessions(islandVisibleSessions)
        switch islandSessionGroup {
        case .none:
            return [
                IslandSessionSection(
                    id: "all",
                    title: "island.section.sessions",
                    sessions: sessions
                )
            ]
        case .state:
            return stateGroupedSections(for: sessions)
        case .agent:
            return AgentTool.allCases.compactMap { tool in
                let list = sessions.filter { $0.tool == tool }
                guard !list.isEmpty else { return nil }
                return IslandSessionSection(id: "agent-\(tool.rawValue)", title: tool.displayName, sessions: list)
            }
        case .project:
            let names = Set(sessions.map(projectGroupName(for:))).sorted {
                $0.localizedStandardCompare($1) == .orderedAscending
            }
            return names.compactMap { name in
                let list = sessions.filter { projectGroupName(for: $0) == name }
                guard !list.isEmpty else { return nil }
                return IslandSessionSection(id: "project-\(name)", title: name, sessions: list)
            }
        }
    }

    var recentSessionCount: Int {
        recentSessions.count
    }

    /// What the closed island's count badge says.
    ///
    /// Counts the same set the opened list shows. It used to count
    /// `surfacedSessions`, which still included the rows that had gone grey — so
    /// the pill could read ×5 and open onto two rows.
    var liveSessionCount: Int {
        islandVisibleSessions.count
    }

    var liveAttentionCount: Int {
        surfacedSessions.filter { $0.phase.requiresAttention }.count
            + (mitamaFeedEnabled ? mitamaFeed.humanTasks.count : 0)
    }

    var liveRunningCount: Int {
        surfacedSessions.filter { $0.phase == .running }.count
    }

    private func sortIslandSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        switch islandSessionSort {
        case .attention:
            return sessions
        case .lastUpdate:
            return sessions.sorted { lhs, rhs in
                if lhs.islandActivityDate == rhs.islandActivityDate {
                    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }
                return lhs.islandActivityDate > rhs.islandActivityDate
            }
        }
    }

    private func stateGroupedSections(for sessions: [AgentSession]) -> [IslandSessionSection] {
        let definitions: [(id: String, title: String, include: (AgentSession) -> Bool)] = [
            ("approval", "island.section.needsApproval", { $0.phase == .waitingForApproval }),
            ("answer", "island.section.needsAnswer", { $0.phase == .waitingForAnswer }),
            ("running", "island.section.inProgress", { $0.phase == .running }),
            ("done", "island.section.justDone", { [completedStaleThreshold] session in
                session.phase == .completed
                    && !session.isStaleCompletedForIsland(at: .now, threshold: completedStaleThreshold.seconds)
            }),
            ("idle", "island.section.idle", { [completedStaleThreshold] session in
                session.phase == .completed
                    && session.isStaleCompletedForIsland(at: .now, threshold: completedStaleThreshold.seconds)
            }),
        ]

        return definitions.compactMap { definition in
            let list = sessions.filter(definition.include)
            guard !list.isEmpty else { return nil }
            return IslandSessionSection(id: "state-\(definition.id)", title: definition.title, sessions: list)
        }
    }

    private func projectGroupName(for session: AgentSession) -> String {
        if let workspace = session.jumpTarget?.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines),
           !workspace.isEmpty {
            return workspace
        }

        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return session.tool.displayName }

        let pieces = title.split(separator: "·", maxSplits: 1).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return pieces.last?.isEmpty == false ? pieces.last! : title
    }

    // MARK: - v6 closed-island derivation

    /// The aggregate UnifiedBars state for the closed island. Waiting beats
    /// running; everything else is idle. Completed sessions are absorbed
    /// directly into idle so the pill never stops on a tick glyph.
    var islandClosedMode: UnifiedBars.Mode {
        let sessions = surfacedSessions
        if sessions.contains(where: { $0.phase.requiresAttention }) { return .waiting }
        if sessions.contains(where: { $0.phase == .running })       { return .running }
        return .idle
    }

    /// The spotlight session powering the center label (if any). Attention
    /// sessions first, then the most recent running one, then whatever's
    /// first.
    var islandClosedSpotlight: AgentSession? {
        surfacedSessions.first(where: { $0.phase.requiresAttention })
            ?? surfacedSessions.first(where: { $0.phase == .running })
            ?? surfacedSessions.first
    }

    /// Text to show in the closed island's center label. Respects the
    /// `islandCenterLabel` user preference.
    func islandClosedLabel() -> String? {
        guard islandCenterLabel != .off,
              let session = islandClosedSpotlight else { return nil }

        switch islandCenterLabel {
        case .off:
            return nil
        case .sessionName:
            let workspace = session.jumpTarget?.workspaceName ?? ""
            if !workspace.isEmpty { return workspace }
            return session.title.isEmpty ? session.tool.displayName : session.title
        case .agentAction:
            let action = session.displayCurrentToolName
            if let action, !action.isEmpty {
                return "\(session.tool.displayName) · \(action)"
            }
            return session.tool.displayName
        }
    }

    /// Right-slot payload derived from the user's `islandRightSlot`
    /// preference and current live state. Returns nil when the preference
    /// is `.none` or there's nothing meaningful to show.
    /// What the closed island says while something is waiting on you, already
    /// localized. Nil when nothing is.
    ///
    /// The count in the right slot answers "how many sessions exist", which on
    /// a busy machine is `×46` and tells you nothing. This answers the question
    /// the island is actually for: is anyone waiting, who, and how long.
    /// Plays the login sequence. Shared by the key and by the raised palm, so
    /// the two cannot drift into behaving differently.
    func playLinkstart() {
        // A fresh session each time: it lives for a few seconds and starting
        // from a clean one is cheaper than reasoning about a stale one. Nil
        // unless the sequence was asked to wait for the phrase, and then the
        // key alone plays it — which is the default. Building the session
        // unconditionally would open the microphone on every press for a
        // sequence that is not going to listen.
        linkstart.soundsAreSuppressed = { [weak self] in
            guard let sound = self?.settings.sound else { return false }
            return !sound.shouldPlayAnything(at: Date())
        }
        let waitsForPhrase = settings.display.linkstartWaitsForPhrase
            && settings.voiceCommand.isEnabled
        linkstart.waitsForPhrase = waitsForPhrase
        linkstart.voice = waitsForPhrase
            ? VoiceCommandSession(settings: settings.voiceCommand)
            : nil
        linkstart.toggle()
    }

    // MARK: - Idle board

    /// What `ambient.backdrop` reads at presentation time. Listing a folder is
    /// cheap, but `present()` runs synchronously on the main actor while a
    /// panel is about to go up, and a resolver that can't afford to block is
    /// safer than one that merely usually doesn't. `refreshAmbientVideoCache`
    /// is the only thing allowed to write this.
    @ObservationIgnored private var cachedAmbientVideos: [URL] = []

    /// Re-lists the ambient video folder off the main actor and swaps the
    /// cache in when done. Called when the folder setting changes and again
    /// whenever the idle board is about to show — never from inside
    /// `ambient.backdrop` itself, which runs at presentation time.
    func refreshAmbientVideoCache() {
        let customPath = settings.display.ambientVideoFolderPath
        Task.detached(priority: .utility) { [weak self] in
            let videos = AmbientVideoFolder.availableVideos(customPath: customPath)
            await MainActor.run { [weak self] in
                self?.cachedAmbientVideos = videos
            }
        }
    }

    /// Tells the board where to get what it draws. Always wired, whether or not
    /// the idle clock is running — the harness presents it directly.
    private func configureAmbientBoard(refreshVideos: Bool = true) {
        ambient.lang = lang
        ambient.board = { [weak self] in
            guard let self else { return .make(for: []) }
            return AmbientBoard.make(
                for: surfacedSessions,
                mitamaAlerts: mitamaFeedEnabled ? mitamaFeed.notifications : [],
                // 旗は取りに行く側（refreshAmbient）の門。描く側で二重に見張ると
                // harness から値を置いた絵が撮れなくなるので、ここは値の有無で出す。
                pulse: mitamaFeed.pulse,
                card: mitamaFeed.learnCard
            )
        }
        ambient.nextEvent = { [weak self] in self?.calendar.band }
        ambient.currentEvent = { [weak self] in self?.calendar.current() }
        ambient.timer = { [weak self] in self?.focusTimer.state ?? .idle }
        ambient.backdrop = { [weak self] in
            guard let self else { return .gradient(.night) }
            return AmbientBackdropPolicy.resolve(
                preference: ambientBackdropPreference,
                availableVideos: cachedAmbientVideos,
                conditions: .init(
                    onBattery: !power.isOnAC,
                    lowPower: power.isLowPowerMode,
                    thermalElevated: power.thermalState == .serious || power.thermalState == .critical
                ),
                isPrimaryDisplay: true
            )
        }
        ambient.nowPlaying = { [weak self] in
            guard let title = self?.nowPlaying.state?.title else { return nil }
            return (title: title, artist: self?.nowPlaying.state?.artist)
        }
        ambient.onDismiss = { [weak self] in self?.idle.markActive() }
        idle.onTick = { [weak self] seconds in self?.considerAmbientBoard(idleFor: seconds) }
        if refreshVideos {
            refreshAmbientVideoCache()
        }
    }

    /// Starts or stops the idle clock to match the setting.
    func startAmbientBoardIfEnabled() {
        configureAmbientBoard()
        guard settings.display.ambientAfterMinutes > 0 else {
            idle.stop()
            ambient.dismiss()
            return
        }
        idle.start()
    }

    // MARK: - Focus timer

    /// Wires the timer coordinator to sound, language and the overlay it
    /// posts its sneak peeks through, then starts the eye-break loop if the
    /// setting says it should already be running.
    private func configureFocusTimer(startAutomatically: Bool) {
        focusTimer.soundSettings = settings.sound
        focusTimer.timerSettings = settings.timer
        focusTimer.lang = lang
        focusTimer.overlay = overlay
        if startAutomatically && settings.timer.eyeBreakEnabled {
            focusTimer.start(.eyeBreak())
        }
    }

    // MARK: - Now playing

    /// Wires the now-playing coordinator to the overlay it posts its
    /// "track changed" sneak peek through, then starts the adapter process
    /// if the setting says it should be running. Safe to call even when the
    /// framework was never vendored — `NowPlayingCoordinator.start()` just
    /// reports itself unavailable in that case rather than failing.
    private func configureNowPlaying(startAutomatically: Bool) {
        nowPlaying.overlay = overlay
        nowPlaying.lang = lang
        nowPlaying.settings = settings.nowPlaying
        if startAutomatically && settings.nowPlaying.enabled {
            nowPlaying.start()
        }
    }

    /// The closed-island accessory's timer input: the real timer's own
    /// remaining time when one is running, falling back to whatever a
    /// harness scenario forced directly (`debugClosedAccessoryTimer`) so
    /// that fixture keeps working ahead of any real timer being active.
    private func focusTimerAccessoryInput(now: Date) -> IslandClosedInputs.Timer? {
        if let snapshot = focusTimer.state.snapshot(at: now) {
            return IslandClosedInputs.Timer(remainingMinutes: snapshot.remainingMinutes, label: snapshot.label)
        }
        return debugClosedAccessoryTimer
    }

    /// The closed-island accessory's now-playing input, the same
    /// real-state-falls-back-to-debug-fixture shape as the timer's.
    private func nowPlayingAccessoryInput() -> IslandClosedInputs.NowPlaying? {
        guard settings.nowPlaying.showsInClosedIsland else { return nil }
        if let state = nowPlaying.state, state.isPlaying || state.title != nil {
            return IslandClosedInputs.NowPlaying(
                isPlaying: state.isPlaying,
                artworkThumbnailPNG: nowPlaying.artworkThumbnail
            )
        }
        return debugClosedAccessoryNowPlaying
    }

    /// Whether the machine being left alone should become a full screen.
    ///
    /// Every refusal here is a case where covering the display would be worse
    /// than doing nothing. A screen that blanks during a call is not a feature:
    /// on 2026-08-29 the login sequence did exactly that three times, into a
    /// meeting, and it is the reason the camera check is in this list.
    private func considerAmbientBoard(idleFor seconds: TimeInterval) {
        let threshold = TimeInterval(settings.display.ambientAfterMinutes * 60)
        guard threshold > 0 else { return }
        guard !ambient.isPresenting else { return }
        guard seconds >= threshold else { return }

        // Focus, screen sharing, a video filling the screen. The same policy
        // that decides whether a notification may interrupt.
        guard !quietScenes.shouldStayQuiet(under: settings.behaviour) else { return }
        // Somebody is on a call. The machine is not idle; the person is
        // listening to it.
        guard !cameraActivation.cameraIsInUseByAnotherApp else { return }
        // The island is already saying something and has been opened on purpose.
        guard overlay.notchStatus == .closed else { return }
        // Nothing to say and no clock worth covering the screen for would be an
        // odd trade, but an empty board is still the machine at rest — the
        // clock is the point. Only the login sequence's own overlay blocks it.
        guard !linkstart.isPresenting else { return }

        // Fired off rather than awaited: this presentation reads whatever is
        // already cached, and the fresh listing lands in time for the next
        // one rather than blocking this one on `FileManager`.
        refreshAmbientVideoCache()
        if mitamaFeedEnabled { mitamaFeed.refreshAmbient() }
        ambient.present()
    }

    // MARK: - Menu bar status item

    /// What the status item's menu draws. A snapshot rather than a live
    /// reference, so `StatusMenuLayout` stays testable without a real
    /// `NSStatusItem` — see its doc comment.
    var statusMenuInputs: StatusMenuInputs {
        StatusMenuInputs(
            isMuted: isSoundMuted,
            cameraIsWatching: cameraActivation.isRunning,
            shelfItemNames: shelf.items.map(\.displayName),
            waitingCount: liveAttentionCount,
            timerRunningLabel: focusTimer.state.snapshot(at: .now)?.label,
            clipboardIsEnabled: settings.clipboard.enabled,
            nowPlayingTrack: nowPlaying.state.flatMap { state in
                state.title.map { StatusMenuInputs.NowPlayingTrack(title: $0, isPlaying: state.isPlaying) }
            },
            ambientListenIsEnabled: settings.ambientListen.isEnabled,
            raphaelStatus: raphaelStatus
        )
    }

    /// A timer's remaining time, for the closed-island accessory, used only
    /// when no real timer is running — a harness scenario sets this directly
    /// to exercise the accessory without starting `focusTimer` for real.
    var debugClosedAccessoryTimer: IslandClosedInputs.Timer?

    /// Same reasoning as `debugClosedAccessoryTimer`, for the now-playing
    /// accessory — a harness scenario sets this directly to exercise the
    /// accessory without a real adapter process running.
    var debugClosedAccessoryNowPlaying: IslandClosedInputs.NowPlaying?

    /// The calendar entry happening right now, if the setting that watches
    /// for one is on. Read by the opened island's join bar and the ambient
    /// board — both want the same fact `islandClosedContent` already has.
    var currentCalendarEvent: UpcomingCalendarEvent.Current? { calendar.current() }

    /// The calendar entry happening now, as a meeting signal — only when it
    /// carries a video-call link, so a lunch slot plus dictation is not a call.
    var currentMeetingCalendarEntry: MeetingCalendarEntry? {
        guard let current = calendar.current(), let url = current.url else { return nil }
        return MeetingCalendarEntry(title: current.title, startsAt: current.startsAt, endsAt: current.endsAt, url: url)
    }

    /// A calendar entry just starting, turned into the plain value the
    /// arbiter needs — nil when the alert setting is off, even if the
    /// watcher itself still has a `current` entry in hand for some other
    /// `now`. Takes `now` rather than defaulting it so it agrees with
    /// whatever moment `islandClosedContent(now:)` was asked about — an
    /// ended meeting has to disappear from the body the instant `now`
    /// passes its `endsAt`, not only at the next five-minute refresh.
    private func liveClosedEventStarted(at now: Date) -> IslandClosedInputs.EventStarted? {
        guard settings.display.alertsWhenEventStarts, MeetingRinger.islandMayRing(meetingAlertOwner), let current = calendar.current(at: now) else { return nil }
        return IslandClosedInputs.EventStarted(
            title: current.title,
            startedAt: current.startsAt,
            endsAt: current.endsAt,
            url: current.url
        )
    }

    /// The sound and the sneak peek for a meeting starting. Called from
    /// `CalendarWatcher.onEventStarted`, which only ever fires while the
    /// watcher is running — the setting gate here is what actually decides
    /// whether the moment is worth announcing.
    private func handleCalendarEventStarted(_ current: UpcomingCalendarEvent.Current) {
        guard settings.display.alertsWhenEventStarts else { return }
        // Ask the one place right now: if it cannot be read, or says another device rings, stay quiet.
        Task { @MainActor in
            await refreshMeetingAlertOwner()
            guard MeetingRinger.islandMayRing(meetingAlertOwner) else { return }
            ringMeetingStart(current)
        }
    }

    func refreshMeetingAlertOwner() async {
        meetingAlertOwner = await mitamaFeed.workLog?.meetingRinger()
    }

    private func ringMeetingStart(_ current: UpcomingCalendarEvent.Current) {
        NotificationSoundService.play(.eventStarting, settings: settings.sound)
        overlay.presentSneakPeek(
            IslandSneakPeek(
                kind: .eventStarting,
                text: current.title,
                icon: "calendar",
                until: Date.now.addingTimeInterval(IslandSneakPeekPolicy.duration(for: .eventStarting))
            )
        )
    }

    /// The closed island's one body slot and one trailing accessory, decided
    /// fresh from whatever is true right now. `IslandClosedArbiter` owns the
    /// priority order; this only turns live state into the plain values it
    /// needs.
    func islandClosedContent(now: Date = .now) -> IslandClosedContent {
        let alerts = mitamaFeedEnabled ? mitamaFeed.notifications : []
        // Decomposed rather than reused as one call: `IslandPeekBand.content`
        // already picks urgent over waiting when both are passed together,
        // which is exactly the ordering `IslandClosedArbiter` needs to make
        // for itself instead of inheriting pre-decided.
        let urgentAlert = IslandPeekBand.content(for: [], mitamaAlerts: alerts, now: now)
        let urgent = urgentAlert.map {
            IslandPeekBand.Content(
                agent: $0.agent,
                subject: $0.subject,
                elapsed: $0.elapsed,
                othersWaiting: $0.othersWaiting + (mitamaFeedEnabled ? mitamaFeed.humanTasks.count : 0),
                sessionTitle: $0.sessionTitle,
                headline: $0.headline
            )
        }
        let sessionWaiting = IslandPeekBand.content(for: surfacedSessions, mitamaAlerts: [], now: now)
        let tasks = mitamaFeedEnabled ? mitamaFeed.humanTasks : []
        let waiting: IslandPeekBand.Content?
        if let request = IslandPeekBand.requestContent(for: tasks, now: now) {
            // 依頼の出どころ（Grok・Dots・Codex など）と件名を出す。agent を固定しない。
            waiting = IslandPeekBand.Content(
                agent: request.agent,
                subject: request.subject,
                elapsed: request.elapsed,
                othersWaiting: request.othersWaiting + surfacedSessions.filter { $0.phase.requiresAttention }.count,
                headline: request.headline
            )
        } else {
            waiting = sessionWaiting
        }

        let inputs = IslandClosedInputs(
            mitamaUrgent: urgent,
            waiting: waiting,
            eventStarted: liveClosedEventStarted(at: now),
            nextEvent: calendar.band,
            showsNextEvent: settings.display.showsNextEvent,
            timer: focusTimerAccessoryInput(now: now),
            // mitama が裏でブラウザを操作している間だけ点く
            automationIsRunning: ecosystemSignals.state.automationIsRunning,
            nowPlaying: nowPlayingAccessoryInput(),
            // macOS lights the camera indicator for as long as the device
            // runs, and the island is the only thing that can say why.
            cameraIsWatching: cameraActivation.phase == .awaitingGesture,
            shelfCount: shelf.items.count,
            holdsInterruption: focusCard.currentCard != nil,
            meetingRecordingMinutes: meetingCapture.phase.recordingMinutes(at: now),
            now: now
        )
        return IslandClosedArbiter.resolve(inputs)
    }

    func islandClosedRightSlotContent() -> IslandRightSlotContent? {
        let sessions = surfacedSessions
        switch islandRightSlot {
        case .none:
            return nil
        case .count:
            // The rows the opened list shows, not every surfaced session, so
            // the badge never reads ×9 over a list of two rows.
            let n = liveSessionCount
            guard n > 0 else { return nil }
            return .count(n)
        case .agents:
            // Display order = order-of-first-observation-in-the-island. A
            // session that later flips visibility (e.g. attachment churn,
            // completed↔running) keeps its existing slot instead of being
            // reshuffled by session.firstSeenAt, which tracks the historical
            // event time and can be older than visible peers. Bulk-observing
            // N sessions at once (e.g. at app launch) breaks the tie by
            // session.firstSeenAt so historical order is preserved.
            stampAgentsGridObservationTickets(for: sessions)
            let ordered = sessions.sorted { a, b in
                let ta = _agentsGridObservedSequence[a.id] ?? .max
                let tb = _agentsGridObservedSequence[b.id] ?? .max
                if ta != tb { return ta < tb }
                return a.id < b.id
            }
            var cells: [AgentGridCell] = []
            if ordered.count <= 9 {
                cells = ordered.map(Self.agentsGridCell(for:))
            } else {
                cells = ordered.prefix(7).map(Self.agentsGridCell(for:))
                cells.append(.overflow(ordered.count - 7))
            }
            return cells.isEmpty ? nil : .agents(cells)
        }
    }

    private func stampAgentsGridObservationTickets(for sessions: [AgentSession]) {
        let newcomers = sessions.filter { _agentsGridObservedSequence[$0.id] == nil }
        guard !newcomers.isEmpty else { return }
        let orderedNewcomers = newcomers.sorted { a, b in
            if a.firstSeenAt != b.firstSeenAt { return a.firstSeenAt < b.firstSeenAt }
            return a.id < b.id
        }
        for session in orderedNewcomers {
            _agentsGridObservedSequence[session.id] = _agentsGridNextTicket
            _agentsGridNextTicket += 1
        }
    }

    private func pruneAgentsGridObservationTicketsIfNeeded() {
        guard _agentsGridObservedSequence.count > Self.agentsGridObservedSequenceLimit else {
            return
        }

        let liveIDs = Set(state.sessions.map(\.id))
        let retainedHistoricalCapacity = max(Self.agentsGridObservedSequenceLimit - liveIDs.count, 0)
        let retainedHistoricalIDs = _agentsGridObservedSequence
            .filter { !liveIDs.contains($0.key) }
            .sorted { $0.value > $1.value }
            .prefix(retainedHistoricalCapacity)
            .map(\.key)
        let retainedIDs = liveIDs.union(retainedHistoricalIDs)
        _agentsGridObservedSequence = _agentsGridObservedSequence.filter {
            retainedIDs.contains($0.key)
        }
    }

    private static func agentsGridCell(for session: AgentSession) -> AgentGridCell {
        let color = Color(hex: session.tool.brandColorHex) ?? .gray
        let state: AgentGridCellState
        if session.phase.requiresAttention {
            state = .waiting
        } else if session.phase == .running {
            state = .running
        } else {
            state = .idle
        }
        return .session(color: color, state: state)
    }

    var shouldShowSessionBootstrapPlaceholder: Bool {
        isResolvingInitialLiveSessions
            && liveSessionCount == 0
            && state.sessions.contains(where: \.isTrackedLiveSession)
    }

    var focusedSession: AgentSession? {
        let delegatedIDs = delegatedSessionIDs
        let visible = state.sessions.filter { !delegatedIDs.contains($0.id) }
        let selected = state.session(id: selectedSessionID).flatMap { delegatedIDs.contains($0.id) ? nil : $0 }
        return selected ?? surfacedSessions.first ?? visible.first(where: { $0.phase.requiresAttention }) ?? visible.first
    }

    var activeIslandCardSession: AgentSession? {
        guard let sessionID = islandSurface.sessionID else {
            return nil
        }

        guard !delegatedSessionIDs.contains(sessionID) else { return nil }
        return state.session(id: sessionID)
    }

    var hasAnySession: Bool {
        !sessions.isEmpty
    }

    var hasCodexSession: Bool {
        sessions.contains(where: { $0.tool == .codex })
    }

    var hasJumpableSession: Bool {
        sessions.contains(where: { $0.jumpTarget != nil })
    }

    var acceptanceSteps: [AcceptanceStep] {
        [
            AcceptanceStep(
                id: "bridge",
                title: "Bridge ready",
                detail: "The app must own the local socket and register as a bridge observer.",
                isComplete: isBridgeReady
            ),
            AcceptanceStep(
                id: "hooks",
                title: "Codex hooks installed",
                detail: "Managed `hooks.json` entries should be present in `~/.codex`.",
                isComplete: hooks.codexHooksInstalled
            ),
            AcceptanceStep(
                id: "overlay",
                title: "Island visible",
                detail: "Show the overlay at least once so the notch/top-bar surface is visible.",
                isComplete: isOverlayVisible
            ),
            AcceptanceStep(
                id: "session",
                title: "A Codex session is observed",
                detail: "Start Codex in Terminal and wait for the first session row to appear.",
                isComplete: hasCodexSession
            ),
            AcceptanceStep(
                id: "jump",
                title: "Jump target captured",
                detail: "At least one session should include terminal jump metadata.",
                isComplete: hasJumpableSession
            ),
        ]
    }

    var acceptanceCompletedCount: Int {
        acceptanceSteps.filter(\.isComplete).count
    }

    var isReadyForFirstAcceptance: Bool {
        acceptanceSteps.prefix(3).allSatisfy(\.isComplete)
    }

    var hasPassedAcceptanceFlow: Bool {
        acceptanceSteps.allSatisfy(\.isComplete)
    }

    var acceptanceStatusTitle: String {
        if hasPassedAcceptanceFlow {
            return "v0.1 acceptance passed"
        }

        if isReadyForFirstAcceptance {
            return "Ready for v0.1 acceptance"
        }

        return "v0.1 acceptance not ready"
    }

    var acceptanceStatusSummary: String {
        if hasPassedAcceptanceFlow {
            return "The current build has completed the first-run checklist end to end."
        }

        if isReadyForFirstAcceptance {
            return "You can start your first acceptance run now. Launch Codex in Terminal and walk the last two steps."
        }

        return "Finish the setup steps in the left column, then start Codex from Terminal."
    }

    func startIfNeeded(
        startBridge: Bool = true,
        shouldPerformBootAnimation: Bool = false,
        loadRuntimeState: Bool = true
    ) {
        guard !hasStarted else {
            return
        }
        hasStarted = true
        // Only a launched app mirrors prompts; models built in tests stay off the network.
        remoteRelay.isEnabled = remoteAnswerEnabled && startBridge

        if loadRuntimeState {
            shelf.load()
            shelf.pruneExpired()
            power.start()
            power.onChange = { [weak self] in
                self?.refreshSustainedCamera()
                self?.refreshKeepAwake()
            }
            configureKeepAwake()
        }

        // Typing in the island borrows application focus and gives it back when
        // the island closes. Leaving by any other route — the user switching
        // apps mid-reply — has to drop the record, or the next reply would send
        // the front to whichever app was there two edits ago.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { @Sendable _ in
            Task { @MainActor in TextInputFocusHandoff.forget() }
        }

        if loadRuntimeState {
            // ponytail: 顔ゲートを消した版に一度でも上がれば不要になる。2026-10 以降に削除する。
            try? FileManager.default.removeItem(at: Self.legacyCameraReferenceURL)
            for key in Self.legacyFaceGateDefaultsKeys {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        // Hot keys are registered process-wide. A harness run would take them
        // away from the copy the user is actually using.
        if !disablesOverlayEventMonitoringDuringHarness {
            startPanelHotkeys()
            startSystemHUDIfNeeded()
        }

        if loadRuntimeState {
            isResolvingInitialLiveSessions = true

            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                // Two passes so the island fills in immediately: the
                // registries first, then the filesystem scan that can take
                // tens of seconds on a large ~/.claude/projects.
                let persisted = self.discovery.loadPersistedSessionPayload()
                await MainActor.run {
                    self.applyStartupDiscoveryPayload(persisted)
                }

                let full = self.discovery.loadStartupDiscoveryPayload()
                await MainActor.run {
                    self.applyStartupDiscoveryPayload(full)
                    Task { await self.reconcilePaseoSessionsOnce() }
                }
            }

            // These are already async or lightweight — safe to start immediately.
            hooks.refreshCodexHookStatus()
            hooks.refreshClaudeHookStatus()
            hooks.refreshCCForkHookStatuses()
            hooks.refreshOpenCodePluginStatus()
            hooks.refreshCursorHookStatus()
            hooks.refreshClaudeUsageState()
            hooks.startClaudeUsageMonitoringIfNeeded { [weak self] in self?.power.isOnAC ?? false }
            if showCodexUsage {
                hooks.refreshCodexUsageState()
                hooks.startCodexUsageMonitoringIfNeeded()
            }
            updateChecker.startIfNeeded()

        } else {
            isResolvingInitialLiveSessions = false
        }
        refreshOverlayDisplayConfiguration()
        ensureOverlayPanel()
        if shouldPerformBootAnimation {
            performBootAnimation()
        }

        guard startBridge else {
            isBridgeReady = false
            lastActionMessage = loadRuntimeState
                ? "Harness mode active. Bridge startup skipped."
                : "Deterministic harness mode active. Runtime discovery and bridge startup skipped."
            harnessRuntimeMonitor?.recordMilestone("bridgeSkipped", message: lastActionMessage)
            return
        }

        startAgentConnections { try bridgeServer.start() }
    }

    func startAgentConnections(bridgeStart: () throws -> Void) {
        connectPaseoQuestions()
        do {
            try bridgeStart()
            connectBridgeObserver()
        } catch {
            isBridgeReady = false
            lastActionMessage = "Failed to start local bridge: \(error.localizedDescription)"
            harnessRuntimeMonitor?.recordMilestone("bridgeStartFailed", message: lastActionMessage)
        }
    }

    func connectPaseoQuestions() {
        paseoConnectionState = paseoQuestions.healthState
        paseoQuestions.onHealthChange = { [weak self] state in
            self?.paseoConnectionState = state
        }
        paseoQuestions.onDelegationChange = { [weak self] ids in
            guard let self else { return }
            self.paseoDelegatedSessionIDs = ids
            if let id = self.islandSurface.sessionID, ids.contains(id) { self.islandSurface = .sessionList() }
            self.synchronizeSelection()
        }
        paseoQuestions.onRequestsChange = { [weak self] requests, previous in
            guard let self else { return }
            for (id, old) in previous where requests[id] == nil {
                if self.shouldSuppressPaseoPendingClearWhileSending(targetSessionID: id, previous: old) {
                    continue
                }
                // 同じ要求のフックが残っていれば放す。別の要求のフックなら島の答え待ちを残す。
                var released = false
                if self.bridgeServer.hasLivePendingHook(sessionID: id) {
                    released = self.bridgeServer.releaseMatchingPaseoHook(old)
                    guard released else { continue }
                }
                let session = self.state.session(id: id)
                let displayID = self.paseoFollowthroughDisplayID(for: id)
                let trackedPromptID = self.paseoAnswerFollowthroughs[displayID]
                    .flatMap { $0.answeredRequestID == old.requestID ? $0.answeredPromptID : nil }
                if trackedPromptID != nil {
                    self.paseoAnswerFollowthroughs.removeValue(forKey: displayID)
                    self.paseoConfirmingResumeSessionIDs.remove(displayID)
                    self.paseoSuccesses.removeValue(forKey: displayID)
                }
                let oldPromptID = trackedPromptID ?? old.question?.prompt.id ?? old.permission?.id
                let currentPromptID = session?.questionPrompt?.id ?? session?.permissionRequest?.id
                if released && session?.phase.requiresAttention == true
                    || oldPromptID != nil && oldPromptID == currentPromptID {
                    self.state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: id,
                        summary: "Paseo側で要求が解消されました。", timestamp: .now)))
                }
            }
            for (id, pending) in requests {
                let displayID = self.paseoFollowthroughDisplayID(for: id)
                if self.paseoAnswerFollowthroughs[displayID]?.answeredRequestID == pending.requestID { continue }
                self.adoptPaseoTitle(pending.binding)
                self.paseoModeLabels[id] = pending.binding.currentModeLabel ?? "モード情報なし"
                if previous[id]?.requestID != pending.requestID {
                    self.paseoErrors.removeValue(forKey: id)
                    self.paseoSuccesses.removeValue(forKey: id)
                }
                if self.state.session(id: id) == nil {
                    self.applyTrackedEvent(.sessionStarted(SessionStarted(
                        sessionID: id, title: pending.binding.title,
                        tool: pending.binding.provider == "codex" ? .codex : .claudeCode,
                        summary: pending.question?.prompt.title ?? pending.permission?.summary ?? pending.name,
                        timestamp: .now, jumpTarget: pending.binding.jumpTarget
                    )), updateLastActionMessage: false)
                }
                if self.state.session(id: id)?.jumpTarget != pending.binding.jumpTarget {
                    self.state.apply(.jumpTargetUpdated(JumpTargetUpdated(sessionID: id,
                        jumpTarget: pending.binding.jumpTarget, timestamp: .now)))
                }
                if self.paseoQuestions.needsParentHandoff(sessionID: id) {
                    self.paseoErrors[id] = "親への引継ぎが必要です。ここから回答できます。"
                }
                let mergesHook = self.bridgeServer.hasMatchingPaseoHook(pending)
                if let question = pending.question { self.paseoSDKQuestionPromptIDs[id] = question.prompt.id }
                if let question = pending.question, self.state.session(id: id)?.questionPrompt?.id != question.prompt.id {
                    let event = AgentEvent.questionAsked(QuestionAsked(sessionID: id, prompt: question.prompt, timestamp: .now))
                    if mergesHook || previous[id]?.requestID == pending.requestID || self.paseoDelegatedSessionIDs.contains(id) { self.state.apply(event) }
                    else { self.applyTrackedEvent(event, updateLastActionMessage: false) }
                } else if let permission = pending.permission, self.state.session(id: id)?.permissionRequest != permission {
                    let event = AgentEvent.permissionRequested(PermissionRequested(sessionID: id, request: permission, timestamp: .now))
                    if mergesHook || previous[id]?.requestID == pending.requestID || self.paseoDelegatedSessionIDs.contains(id) { self.state.apply(event) }
                    else { self.applyTrackedEvent(event, updateLastActionMessage: false) }
                }
            }
            self.refreshForwardedPaseoQuestions()
            self.synchronizeSelection()
            self.refreshOverlayPlacementIfVisible()
            self.refreshSustainedCamera()
        }
        paseoQuestions.start()
    }

    func authoritativePaseoTitle(sessionID: String) -> String? {
        guard let binding = paseoQuestions.knownBinding(sessionID: sessionID), binding.sessionID == sessionID else { return nil }
        let title = binding.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title == "Paseo" ? nil : title
    }

    func forwardedPaseoQuestionSource(sessionID: String) -> (childSessionID: String, title: String)? {
        guard let child = forwardedQuestionTargets[sessionID],
              paseoQuestions.parentSessionID(for: child) == sessionID,
              let pending = paseoQuestions.requests[child],
              pending.question?.prompt.id == state.session(id: sessionID)?.questionPrompt?.id else { return nil }
        return (child, pending.binding.title)
    }

    private func refreshForwardedPaseoQuestions() {
        var sessions = state.sessions
        let previousProjections = forwardedQuestionSnapshots
        let previousTargets = forwardedQuestionTargets
        for (parent, projected) in previousProjections {
            let target = previousTargets[parent]
            let submitted = paseoAnswerFollowthroughs[parent]
            let isTracking = paseoSendingSessionIDs.contains(parent)
                || (submitted != nil && submitted?.answeredPromptID == projected.questionPrompt?.id)
            let nextChildIsWaiting = paseoQuestions.questions.keys.contains { child in
                child != target && paseoQuestions.parentSessionID(for: child) == parent
            }
            if isTracking, !nextChildIsWaiting, let target,
               paseoQuestions.requests[parent] == nil,
               (paseoQuestions.requests[target] == nil
                || paseoQuestions.requests[target]?.requestID == submitted?.answeredRequestID),
               state.session(id: parent)?.questionPrompt?.id == projected.questionPrompt?.id { continue }
            forwardedQuestionTargets.removeValue(forKey: parent)
            forwardedQuestionSnapshots.removeValue(forKey: parent)
            let original = forwardedQuestionOriginals.removeValue(forKey: parent)
            if let index = sessions.firstIndex(where: { $0.id == parent }),
               let original {
                if sessions[index] == projected { sessions[index] = original }
                else if sessions[index].questionPrompt?.id == projected.questionPrompt?.id,
                        paseoQuestions.requests[parent] == nil {
                    sessions[index].questionPrompt = original.questionPrompt
                    if sessions[index].phase == .waitingForAnswer { sessions[index].phase = original.phase }
                    if sessions[index].summary == projected.summary { sessions[index].summary = original.summary }
                }
            }
        }
        paseoQuestionOrder = paseoQuestionOrder.filter { paseoQuestions.questions[$0.key] != nil }
        for child in paseoQuestions.questions.keys.sorted() where paseoQuestionOrder[child] == nil {
            paseoQuestionOrder[child] = paseoQuestionTicket
            paseoQuestionTicket += 1
        }
        let children = paseoQuestions.questions.keys.sorted { (paseoQuestionOrder[$0] ?? 0) < (paseoQuestionOrder[$1] ?? 0) }
        for child in children {
            guard let parent = paseoQuestions.parentSessionID(for: child),
                  paseoQuestions.requests[parent] == nil, forwardedQuestionTargets[parent] == nil,
                  let pending = paseoQuestions.requests[child], let question = pending.question,
                  paseoAnswerFollowthroughs[parent]?.answeredRequestID != pending.requestID,
                  let binding = paseoQuestions.knownBinding(sessionID: parent) else { continue }
            if !sessions.contains(where: { $0.id == parent }) {
                sessions.append(AgentSession(id: parent, title: binding.title,
                    tool: binding.provider == "codex" ? .codex : .claudeCode, origin: .live, attachmentState: .attached, phase: .running,
                    summary: "Paseo", updatedAt: .now, jumpTarget: binding.jumpTarget))
            }
            guard let index = sessions.firstIndex(where: { $0.id == parent }) else { continue }
            let title = binding.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if sessions[index].jumpTarget?.terminalApp == "Paseo", !title.isEmpty, title != "Paseo" {
                sessions[index].title = title
            }
            guard !sessions[index].phase.requiresAttention else { continue }
            paseoModeLabels[parent] = binding.currentModeLabel ?? "モード情報なし"
            forwardedQuestionOriginals[parent] = sessions[index]
            sessions[index].phase = .waitingForAnswer
            sessions[index].summary = "子からの質問: \(pending.binding.title)"
            sessions[index].questionPrompt = question.prompt
            paseoSDKQuestionPromptIDs[parent] = question.prompt.id
            forwardedQuestionTargets[parent] = child
            forwardedQuestionSnapshots[parent] = sessions[index]
        }
        for parent in Set(previousTargets.keys).union(forwardedQuestionTargets.keys) {
            if previousTargets[parent] != forwardedQuestionTargets[parent]
                || previousProjections[parent]?.questionPrompt?.id != forwardedQuestionSnapshots[parent]?.questionPrompt?.id {
                paseoErrors.removeValue(forKey: parent)
                paseoSuccesses.removeValue(forKey: parent)
                paseoSendingSessionIDs.remove(parent)
            }
        }
        state = SessionState(sessions: sessions)
    }

    /// `liveClaudeSessionIDs` brings back Paseo conversations the island has no
    /// row for: an idle one fires no hook, so after a relaunch it would stay
    /// invisible until the user next spoke to it.
    func reconcilePaseoSessionsOnce(
        liveClaudeSessionIDs: Set<String> = ProcessMonitoringCoordinator.liveClaudeSessionIDs()
    ) async {
        // Rows rebuilt from transcripts at launch carry no host, so they are
        // matched too unless a terminal already claims them.
        let terminalOwned = Set(state.sessions.filter {
            $0.jumpTarget.map { !["Paseo", "Unknown", ""].contains($0.terminalApp) } ?? false
        }.map(\.id))
        let ids = Set(state.sessions.filter { $0.jumpTarget?.terminalApp == "Paseo" }.map(\.id))
            .union(liveClaudeSessionIDs.subtracting(terminalOwned))
        guard !ids.isEmpty else { return }
        do {
            let bindings = try await paseoQuestions.reconcileBindings(sessionIDs: ids)
            for (id, binding) in bindings {
                let existing = state.session(id: id)
                if liveClaudeSessionIDs.contains(id), binding.provider == "claude",
                   existing == nil || existing?.isVisibleInIsland == false {
                    state.apply(.sessionStarted(SessionStarted(
                        sessionID: id, title: binding.title, tool: .claudeCode, origin: .live,
                        initialPhase: .completed, summary: existing?.summary ?? "", timestamp: existing?.updatedAt ?? .now,
                        jumpTarget: binding.jumpTarget, claudeMetadata: existing?.claudeMetadata)))
                }
                adoptPaseoTitle(binding)
                state.apply(.jumpTargetUpdated(JumpTargetUpdated(sessionID: id, jumpTarget: binding.jumpTarget, timestamp: .now)))
                paseoModeLabels[id] = binding.currentModeLabel ?? "モード情報なし"
                if paseoQuestions.sessionsWithoutPending.contains(id),
                   forwardedPaseoQuestionSource(sessionID: id) == nil,
                   !bridgeServer.hasLivePendingHook(sessionID: id),
                   state.session(id: id)?.phase.requiresAttention == true {
                    state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: id,
                        summary: "Paseo側に未回答の要求はありません。", timestamp: .now)))
                }
            }
            synchronizeSelection()
        } catch { /* Leave unmatched or unavailable sessions intact. */ }
    }

    private func adoptPaseoTitle(_ binding: PaseoAgentBinding) {
        let title = binding.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != "Paseo", state.session(id: binding.sessionID)?.title != title else { return }
        var sessions = state.sessions
        guard let index = sessions.firstIndex(where: { $0.id == binding.sessionID }) else { return }
        sessions[index].title = title
        state = SessionState(sessions: sessions)
    }

    private func schedulePaseoBindingLookup(sessionID: String) {
        guard !paseoLookedUpSessionIDs.contains(sessionID) else { return }
        paseoLookupSessionIDs.insert(sessionID)
        guard paseoBindingLookupTask == nil else { return }
        paseoBindingLookupTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            while !self.paseoLookupSessionIDs.isEmpty {
                let ids = self.paseoLookupSessionIDs
                self.paseoLookedUpSessionIDs.formUnion(ids)
                do {
                    let bindings = try await self.paseoQuestions.reconcileBindings(sessionIDs: ids)
                    for (id, binding) in bindings {
                        self.adoptPaseoTitle(binding)
                        self.state.apply(.jumpTargetUpdated(JumpTargetUpdated(sessionID: id, jumpTarget: binding.jumpTarget, timestamp: .now)))
                        self.paseoModeLabels[id] = binding.currentModeLabel ?? "モード情報なし"
                    }
                } catch { /* Restore user notifications when lookup cannot confirm ownership. */ }
                self.paseoLookupSessionIDs.subtract(ids)
                self._cachedSessionBuckets = nil
                for id in ids {
                    if let event = self.paseoDeferredEvents.removeValue(forKey: id), !self.paseoDelegatedSessionIDs.contains(id) {
                        self.applyTrackedEvent(event)
                    }
                }
                self.synchronizeSelection()
            }
            self.paseoBindingLookupTask = nil
        }
    }

    // MARK: - Bridge observer connection

    private static let bridgeReconnectDelay: Duration = .seconds(2)
    private static let bridgeMaxReconnectDelay: Duration = .seconds(30)

    private func connectBridgeObserver() {
        bridgeTask?.cancel()
        bridgeReconnectTask?.cancel()

        // Explicitly disconnect the old client so its DispatchSource is
        // cancelled deterministically rather than relying on dealloc timing.
        bridgeClient.disconnect()

        // Create a fresh client for each connection attempt so we don't
        // have to worry about stale file-descriptor state.
        let client = LocalBridgeClient()
        bridgeClient = client

        let stream: AsyncThrowingStream<AgentEvent, Error>
        do {
            stream = try client.connect()
        } catch {
            isBridgeReady = false
            lastActionMessage = "Failed to connect bridge observer: \(error.localizedDescription)"
            scheduleBridgeReconnect()
            return
        }

        // A single task handles both registration and event consumption so
        // there is no untracked task that could race with a reconnect.
        bridgeTask = Task { [weak self] in
            guard let self else { return }

            do {
                try await client.send(.registerClient(role: .observer))
                self.isBridgeReady = true
                self.lastActionMessage = "Bridge ready. Waiting for Claude and Codex hook events."
                self.harnessRuntimeMonitor?.recordMilestone("bridgeReady", message: self.lastActionMessage)
            } catch {
                guard !Task.isCancelled else { return }
                self.isBridgeReady = false
                self.lastActionMessage = "Failed to register bridge observer: \(error.localizedDescription)"
                self.harnessRuntimeMonitor?.recordMilestone(
                    "bridgeRegistrationFailed",
                    message: self.lastActionMessage
                )
                self.scheduleBridgeReconnect()
                return
            }

            do {
                for try await event in stream {
                    self.applyTrackedEvent(event)
                }
            } catch {}

            // Stream ended (server closed our connection or transient error).
            // Mark as disconnected and schedule reconnection.
            guard !Task.isCancelled else { return }
            self.isBridgeReady = false
            self.lastActionMessage = "Bridge observer disconnected. Reconnecting…"
            self.harnessRuntimeMonitor?.recordMilestone("bridgeDisconnected", message: self.lastActionMessage)
            self.scheduleBridgeReconnect()
        }
    }

    private func scheduleBridgeReconnect() {
        bridgeReconnectTask?.cancel()
        bridgeReconnectTask = Task { [weak self] in
            var delay = Self.bridgeReconnectDelay
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.connectBridgeObserver()
                // If we're now connected, stop retrying.
                if self.isBridgeReady { return }
                delay = min(delay * 2, Self.bridgeMaxReconnectDelay)
            }
        }
    }

    func select(sessionID: String) {
        selectedSessionID = sessionID
    }

    // MARK: - Overlay forwarding

    func toggleOverlay() { overlay.toggleOverlay() }
    func notchOpen(reason: NotchOpenReason, surface: IslandSurface = .sessionList()) {
        if reason == .handGesture {
            NotificationSoundService.play(.islandOpenedByGesture, settings: settings.sound)
        }
        overlay.notchOpen(reason: reason, surface: surface)
        // Opening is when the owner looks: read the queue now rather than at the next 60s tick.
        if mitamaFeedEnabled { mitamaFeed.refreshIfStale(.islandOpened) }
    }
    func notchClose() { overlay.notchClose() }

    /// 呼びかけの状態を1行に出し、呼びかけと結果の時は島を開く。受付・承認はここではしない。
    func presentJarvisSummon(_ summon: JarvisSummon) {
        jarvisSummon = summon
        jarvisSummonClearTask?.cancel()
        if !summon.state.persists {
            jarvisSummonClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.jarvisSummonLingerSeconds))
                guard !Task.isCancelled, let self, self.jarvisSummon == summon else { return }
                self.jarvisSummon = nil
            }
        }
        if summon.state.opensIsland, overlay.notchStatus != .opened {
            notchOpen(reason: .voice)
        }
    }
    func notchPop() { overlay.notchPop() }
    func performBootAnimation() { overlay.performBootAnimation() }
    /// Opens the camera window, or opens the island outright when the window is
    /// already up — pressing the key twice is the escape hatch.
    func beginTouchlessActivation() {
        if cameraActivation.begin() {
            notchOpen(reason: .handGesture)
        }
    }

    /// ポーズを覚える時間。5 秒（通常の窓）では 1 回外すと終わってしまう。
    static let gestureRehearsalSeconds: TimeInterval = 20

    /// 練習を始める。島は開かず、認識したものが `gestureRehearsal` に積まれる。
    func beginGestureRehearsal() {
        gestureRehearsal.start(seconds: Self.gestureRehearsalSeconds) { [weak self] in
            self?.cameraActivation.stop()
        }
        guard cameraActivation.beginRehearsal(seconds: Self.gestureRehearsalSeconds) else {
            // 機能が切れている・権限が無いなど。カメラが開かないなら練習も無い。
            gestureRehearsal.stop()
            return
        }
    }

    func endGestureRehearsal() {
        gestureRehearsal.stop()
        cameraActivation.stop()
    }

    /// The session a spoken answer would go to, and the options it offers.
    ///
    /// Nil when nothing is waiting. That is what keeps the microphone shut: the
    /// feature exists to answer a question that has already been asked, so
    /// there is never a reason to listen at any other moment.
    private var voiceAnswerTarget: (session: AgentSession, options: [String])? {
        if let waiting = pendingApprovalSessions.first {
            return (waiting, [])
        }
        if let asking = surfacedSessions.first(where: { $0.questionPrompt != nil }),
           let prompt = asking.questionPrompt {
            return (asking, prompt.options)
        }
        return nil
    }

    /// Takes files onto the shelf. Says something only when it cannot.
    ///
    /// A file that landed is already on screen — the chip is right there. A
    /// refusal is the only thing worth a word, and it must not cost the
    /// user the full island: `present(notice:)` opens it, which is a bigger
    /// interruption than "no" deserves. Closed, it goes out as a `.shelf`
    /// sneak peek instead — the same brief, closed-only channel `notchPop()`
    /// uses for a plain drop, just with something to say.
    /// Returns whether anything actually landed, so the caller can answer for
    /// it — the closed island has no room to say so in words.
    @discardableResult
    func putOnShelf(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        let before = shelf.items.count
        if let refusal = shelf.accept(urls) {
            // Closed: a refusal must not be the thing that opens the island.
            // Already open: it already has a notice bar for exactly this, and
            // showing it there opens nothing that was not open already.
            if overlay.notchStatus == .closed {
                overlay.presentSneakPeek(
                    IslandSneakPeek(
                        kind: .shelf,
                        text: lang.t(refusal.noticeKey),
                        icon: "tray.full",
                        until: Date.now.addingTimeInterval(overlay.sneakPeekDurationProvider(.shelf))
                    )
                )
            } else {
                present(notice: lang.t(refusal.noticeKey))
            }
        }
        return shelf.items.count > before
    }

    /// Puts a sentence on the island for a few seconds.
    ///
    /// Opens the island if it was closed — the camera shortcut is pressed with
    /// the island shut, so without this its failures would have nowhere to
    /// appear — and closes it again afterwards if that is how it was found.
    func present(notice text: String) {
        guard let next = IslandNoticeQueue.accept(text, over: notice, at: Date()) else { return }
        notice = next

        if overlay.notchStatus == .closed {
            noticeOpenedTheIsland = true
            overlay.notchOpen(reason: .notification)
        }

        noticeExpiry?.cancel()
        noticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(IslandNotice.lifetime))
            guard !Task.isCancelled else { return }
            self?.clearNotice()
        }
    }

    /// Takes the sentence away, and the island with it if it came for this.
    /// How long to wait before asking again whether the island may fold away.
    static let noticeCloseRetryDelay: TimeInterval = 0.5

    /// True while the camera or the microphone is open for a hands-free answer.
    ///
    /// One open at the start and one fold at the end. What happens in between
    /// is the same gesture still going on.
    var isHandsFreeSessionRunning: Bool {
        cameraActivation.isRunning || voiceAnswer.isRunning
    }

    func clearNotice() {
        noticeExpiry?.cancel()
        noticeExpiry = nil
        notice = nil

        guard noticeOpenedTheIsland else { return }

        // A voice or camera status opens the island, and when the words expire
        // the island goes with them. Two things must not have that happen
        // underneath them: a file on its way down, and a hands-free answer in
        // progress — the camera and the microphone say several things on their
        // way through, and folding between each one is the island opening and
        // closing three times for one gesture. Both are seconds long, so this
        // asks again shortly rather than deciding now.
        if overlay.isCarryingFilesOverIsland || isHandsFreeSessionRunning {
            noticeExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.noticeCloseRetryDelay))
                guard !Task.isCancelled else { return }
                self?.clearNotice()
            }
            return
        }

        noticeOpenedTheIsland = false
        // Something arrived while the notice was up — a card, the user opening
        // the list. That is now the reason the island is open, not this.
        guard voiceAnswerTarget == nil, overlay.notchOpenReason == .notification else { return }
        overlay.notchClose()
    }

    /// Opens or closes the camera according to whether a raised hand would mean
    /// anything right now.
    ///
    /// The rule is deliberately narrow — island open **and** a card waiting —
    /// so the camera light is never on without something on screen to explain
    /// it. Called from every place either half can change.
    func refreshSustainedCamera() {
        // Standing input, or the narrow rule. The narrow one keeps the green
        // light meaning exactly one thing — something is waiting on you — so
        // widening it is a switch the user has to throw on purpose.
        let handWouldMeanSomething = settings.cameraGesture.staysOpen
            || (overlay.notchStatus != .closed && voiceAnswerTarget != nil)
        guard handWouldMeanSomething else {
            lastPowerRefusal = nil
            cameraActivation.endSustained()
            return
        }

        // This is the one path that runs a capture session for minutes rather
        // than seconds, so it asks the machine whether it can afford to.
        power.refresh()
        if let refusal = CameraPowerPolicy.refusal(for: power.conditions) {
            cameraActivation.endSustained()
            // Once per run of refusals. Saying it on every arriving card would
            // turn a reasonable limit into nagging.
            if lastPowerRefusal != refusal {
                lastPowerRefusal = refusal
                present(notice: lang.t(refusal.noticeKey))
            }
            return
        }

        lastPowerRefusal = nil
        cameraActivation.beginSustained()
    }

    /// A ring resolving into a check and your name on the closed island,
    /// right after the screen unlocks.
    ///
    /// A presentation, not a security check: macOS has already unlocked the
    /// screen by the time this runs. Nothing here decides whether to let
    /// A job the owner queued finished. Says so for a few seconds on the
    /// closed island and nothing more — the Hub has the details.
    private func presentJobCompletedPeek(_ completion: MitamaJobCompletion) {
        guard jobSignalEnabled else { return }
        let objective = completion.objective.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = objective.count > 40 ? String(objective.prefix(40)) + "…" : objective
        overlay.presentSneakPeek(
            IslandSneakPeek(
                kind: .jobDone,
                text: text.isEmpty ? lang.t("island.signal.jobDone") : text,
                icon: "checkmark.circle",
                gauge: nil,
                until: Date.now.addingTimeInterval(
                    IslandSneakPeekPolicy.duration(for: .jobDone)
                )
            )
        )
    }

    /// anyone in.
    private func presentLockScanGreeting() {
        guard settings.lockScan.enabled else { return }

        let startedAt = Date.now
        let until = startedAt.addingTimeInterval(LockScanSequence.duration)
        let name = Self.shortDisplayName(from: NSFullUserName())

        overlay.presentSneakPeek(
            IslandSneakPeek(
                kind: .lockScan,
                text: name,
                icon: "person.crop.circle",
                gauge: nil,
                until: until
            )
        )
        NotificationSoundService.play(.lockScan, settings: settings.sound)

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(LockScanSequence.confirmedAt))
            guard let self, !Task.isCancelled else { return }
            NotificationSoundService.play(.unlock, settings: self.settings.sound)
        }

        guard settings.lockScan.usesCamera else { return }
        // Never lets the camera hold up or change the ring's own timing —
        // this only asks whether it can swap the eventual check for a face
        // glyph, and only if the answer arrives before the ring has landed.
        cameraActivation.beginFaceCheck(maxDuration: 2) { [weak self] in
            guard let self, Date.now.timeIntervalSince(startedAt) < LockScanSequence.confirmedAt else { return }
            // Swaps the glyph on the peek already showing rather than
            // re-presenting a new one — `presentSneakPeek` treats every call
            // as a fresh candidate under `IslandSneakPeekPolicy`, which has
            // no reason to exist for changing one field of what is already
            // on screen.
            self.overlay.updateSneakPeek(where: .lockScan) { peek in
                IslandSneakPeek(kind: peek.kind, text: peek.text, icon: "face.smiling", gauge: peek.gauge, until: peek.until)
            }
        }
    }

    /// The first word of a full name — "Taiki" out of "Taiki Mishima" — or
    /// the whole string when it has no space to split on. Falls back to the
    /// short POSIX username when macOS has no full name to give.
    static func shortDisplayName(from fullName: String) -> String {
        let trimmed = fullName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return NSUserName() }
        return trimmed.split(separator: " ").first.map(String.init) ?? trimmed
    }

    func beginVoiceAnswer() {
        guard let target = voiceAnswerTarget else {
            Self.voiceLogger.notice("Nothing is waiting; the microphone stays shut")
            present(notice: lang.t("voice.status.nothingToAnswer"))
            return
        }
        Self.voiceLogger.notice("Answering \(target.session.id, privacy: .public) with \(target.options.count) option(s)")
        voiceAnswer.begin(options: target.options)
    }

    /// Carries out what was heard, against the card that was waiting when the
    /// answer arrived — not the one that was waiting when the key was pressed.
    /// Several seconds pass in between and the agent may have moved on.
    private func apply(_ intent: VoiceIntent, heard: String) {
        guard let target = voiceAnswerTarget else {
            present(notice: lang.t("voice.status.nothingToAnswer"))
            return
        }

        switch intent {
        case .approve:
            // A recogniser that writes "Linkスタート" for "リンクスタート" will
            // eventually write something that reads as "はい". On a file read
            // that costs a moment; on a shell command it is not recoverable, so
            // the dangerous half is made to say itself twice.
            let risk = PermissionRisk.of(toolName: target.session.permissionRequest?.toolName)
            let now = Date()
            if VoiceApprovalGate.needsSecondSay(
                risk: risk,
                pending: voiceApprovalPending,
                sessionID: target.session.id,
                now: now
            ) {
                voiceApprovalPending = .init(sessionID: target.session.id, askedAt: now)
                present(notice: voiceNeedsConfirmation(heard))
                return
            }
            voiceApprovalPending = nil
            approvePermission(for: target.session.id, action: .allowOnce, expectedRequestID: target.session.permissionRequest?.id)
        case .deny:
            // No second question on the way out. Refusing is the safe answer,
            // and making it harder than approving would be the wrong shape.
            voiceApprovalPending = nil
            approvePermission(for: target.session.id, action: .deny, expectedRequestID: target.session.permissionRequest?.id)
        case let .chooseOption(index):
            guard index < target.options.count else {
                present(notice: voiceNotUnderstood(heard))
                return
            }
            answerQuestion(
                for: target.session.id,
                answer: QuestionPromptResponse(answer: target.options[index])
            )
        case .unrecognised:
            // Say what was heard rather than a bare failure. Half the time the
            // recogniser heard something quite different from what was said,
            // and that is the only way to find out.
            present(notice: voiceNotUnderstood(heard))
        }
    }

    private func voiceNeedsConfirmation(_ heard: String) -> String {
        lang.t("voice.approve.confirmAgain").replacingOccurrences(of: "{heard}", with: heard)
    }

    private func voiceNotUnderstood(_ heard: String) -> String {
        lang.t("voice.status.notUnderstood").replacingOccurrences(of: "{heard}", with: heard)
    }
    func ensureOverlayPanel() { overlay.ensureOverlayPanel() }
    func showOverlay() { overlay.showOverlay() }
    func hideOverlay() { overlay.hideOverlay() }
    func expandNotificationToSessionList(clearExpansion: Bool = false) {
        overlay.expandNotificationToSessionList(clearExpansion: clearExpansion)
    }
    func refreshOverlayDisplayConfiguration() { overlay.refreshOverlayDisplayConfiguration() }
    func refreshOverlayPlacement() { overlay.refreshOverlayPlacement() }
    private func refreshOverlayPlacementIfVisible() { overlay.refreshOverlayPlacementIfVisible() }
    func notePointerInsideIslandSurface() { overlay.notePointerInsideIslandSurface() }
    func handlePointerExitedIslandSurface() { overlay.handlePointerExitedIslandSurface() }
    private func presentNotificationSurface(_ surface: IslandSurface) { overlay.presentNotificationSurface(surface) }
    private func reconcileIslandSurfaceAfterStateChange() { overlay.reconcileIslandSurfaceAfterStateChange() }
    func dismissNotificationSurfaceIfPresent(for sessionID: String) { overlay.dismissNotificationSurfaceIfPresent(for: sessionID) }
    private func dismissOverlayForJump() { overlay.dismissOverlayForJump() }

    /// Seconds the panel waits after the pointer leaves before folding back.
    /// Tests set it to zero so the collapse stays synchronous.
    var pointerExitCollapseGrace: TimeInterval {
        get { overlay.pointerExitCollapseGrace }
        set { overlay.pointerExitCollapseGrace = newValue }
    }

    /// Answers whether a file is being carried over the island. Tests replace it.
    var carriedFileDragProbe: () -> Bool {
        get { overlay.carriedFileDragProbe }
        set { overlay.carriedFileDragProbe = newValue }
    }

    var shouldAutoCollapseOnMouseLeave: Bool { overlay.shouldAutoCollapseOnMouseLeave }
    var autoCollapseOnMouseLeaveRequiresPriorSurfaceEntry: Bool { overlay.autoCollapseOnMouseLeaveRequiresPriorSurfaceEntry }

    var islandMayBeVisible: Bool { overlay.islandMayBeVisible }
    var showsNotificationCard: Bool { overlay.showsNotificationCard }
    var shouldDeferTimedNotificationAutoCollapse: Bool { overlay.shouldDeferTimedNotificationAutoCollapse }
    var hasPendingNotificationAutoCollapse: Bool { overlay.hasPendingNotificationAutoCollapse }

    func loadDebugSnapshot(
        _ snapshot: IslandDebugSnapshot,
        presentOverlay: Bool = false,
        autoCollapseNotificationCards: Bool = false
    ) {
        state = SessionState(sessions: snapshot.sessions)
        selectedSessionID = snapshot.selectedSessionID ?? snapshot.sessions.first?.id
        lastActionMessage = "Loaded debug scenario: \(snapshot.title)."
        harnessRuntimeMonitor?.recordMilestone("scenarioLoaded", message: snapshot.title)
        if let isQuestion = snapshot.debugPaseoQuestion {
            paseoQuestions.stop()
            paseoQuestions = PaseoHarnessFixture.coordinator(isQuestion: isQuestion)
            connectPaseoQuestions()
            Task { await paseoQuestions.poll() }
        }


        overlay.applyOverlayState(from: snapshot, presentOverlay: presentOverlay, autoCollapseNotificationCards: autoCollapseNotificationCards)

        // A scenario forces this directly to exercise the closed-island
        // accessory without a real timer running. Always set, never left
        // over from whatever scenario loaded before this one.
        debugClosedAccessoryTimer = snapshot.debugAccessoryTimer
        // Always reset, whether or not this scenario forces the layout, so a
        // previous scenario's override never bleeds into this one's capture.
        debugForcesExternalLayout = snapshot.forcesExternalLayout
        // Same reasoning for the timer itself: always reset, whether or not
        // this scenario poses one, so a previous scenario's timer never
        // bleeds into this one's screenshot.
        focusTimer.loadDebugState(snapshot.debugTimerState ?? .idle)
        debugClosedAccessoryNowPlaying = snapshot.debugAccessoryNowPlaying
        nowPlaying.loadDebugState(snapshot.debugNowPlayingState)

        // mitama の 3 つの信号。実機では lsof・Codex の台帳・ジョブの
        // データベースから来るので、撮るときは値を置いてポーリングを止める。
        // ここも毎回リセットする——前のシナリオのランプが残ると、次の絵が
        // 嘘になる。
        let signals = snapshot.debugEcosystemSignals ?? EcosystemSignalsFixture()
        ecosystemSignals.loadFixture(
            automationIsRunning: signals.automationIsRunning,
            activity: signals.automationActivity,
            codexFailure: signals.codexFailure
        )
        mitamaFeed.loadJobSummaryFixture(signals.jobSummary)
        mitamaFeed.loadProposalsFixture(signals.proposals)

        // Exercises the real `CalendarWatcher.loadFixture` path: the closed
        // body, the opened island's join bar, and the ambient board all read
        // `calendar.current` the same way a live refresh would leave it.
        if let currentEvent = snapshot.debugCurrentEvent {
            calendar.loadFixture(band: calendar.band, current: currentEvent)
        }

        if let sneakPeek = snapshot.debugSneakPeek {
            overlay.presentSneakPeek(sneakPeek)
        }

        if snapshot.presentsAmbientBoard {
            // Its own full-screen panel, so a scenario has to ask for it — the
            // same reason the completion banner does.
            mitamaFeed.loadAmbientFixture(pulse: snapshot.debugPulse, card: snapshot.debugLearnCard)
            ambient.cardElapsedOverride = snapshot.debugCardElapsed
            configureAmbientBoard(refreshVideos: !HarnessLaunchConfiguration().isNoninteractiveSnapshot)
            if let ambientDate = snapshot.debugAmbientDate {
                // Pinned so a headless capture always lands on the same
                // gradient, rather than whichever phase the wall clock
                // happens to be in when the harness runs.
                ambient.backdrop = { .gradient(TimeOfDay.phase(for: ambientDate)) }
            }
            ambient.present()
        }

        if snapshot.presentsLinkstart {
            // Also its own full-screen panel. Pinned partway through rather
            // than started fresh, so a screenshot doesn't have to wait out
            // several real seconds of animation to find something worth
            // capturing.
            linkstart.presentForHarness(elapsedOverride: snapshot.linkstartElapsedOverride)
        }

        if let banner = snapshot.completionBanner {
            // The same open handler production uses, so what the harness
            // captures is what ships — including the affordance that says the
            // banner leads somewhere.
            completionBanner.present(
                banner,
                on: overlay.overlayPanelController.currentOverlayScreen,
                onOpen: { [weak self] sessionID in
                    self?.openCompletionSummary(for: sessionID)
                }
            )
        }

        if !snapshot.shelfItems.isEmpty {
            // Straight into memory rather than through `accept`, so a harness
            // run never copies anything into the real Application Support
            // shelf folder. Forced open because there is no pointer here to
            // hover with.
            shelf.loadFixture(snapshot.shelfItems)
            debugShelfBadgeForcedExpanded = true
        }

        // Same reasoning as the shelf fixture above: straight into memory,
        // never through `record(_:)`, so a harness run never touches the
        // real pasteboard or the real Application Support clipboard folder.
        clipboard.loadFixture(snapshot.debugClipboardItems)

        // Straight into the mirror the island draws from, not through the
        // store: a harness run must not write the real resume_cards.jsonl.
        if let focusCardFixture = snapshot.debugFocusCard {
            focusCard = focusCardFixture
        }
    }

    func showSettings() {
        if let opener = openSettingsWindow {
            opener()
        } else {
            // First-launch fallback: SwiftUI's `openWindow` closure is registered
            // by `SettingsWindowContent.onAppear`, which doesn't fire until the
            // settings window renders the first time. Send the standard
            // `showSettingsWindow:` responder action (macOS 13+) so it fires
            // the `CommandGroup(.appSettings)` button that opens the window.
            NSApp.sendAction(NSSelectorFromString("showSettingsWindow:"), to: nil, from: nil)
        }
        if let window = NSApp.windows.first(where: { $0.title == "Open Island Settings" }) {
            window.orderFrontRegardless()
            window.makeKey()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens Settings on the Setup tab so the user can install hooks.
    /// Used by every "Set up agents" CTA in the empty-state UI. A
    /// dedicated first-run onboarding window will replace this in a
    /// later PR; until then this is the canonical entry point.
    func showOnboarding() {
        showSettings()
        NotificationCenter.default.post(name: .openIslandSelectSetupTab, object: nil)
    }

    func showSettings(tab rawValue: String) {
        showSettings()
        NotificationCenter.default.post(name: .openIslandSelectSettingsTab, object: rawValue)
    }

    func toggleSoundMuted() {
        isSoundMuted.toggle()
    }

    func approveFocusedPermission(_ approved: Bool) {
        guard let session = focusedSession else { return }
        approvePermission(for: session.id, approved: approved)
    }

    func answerFocusedQuestion(_ answer: String) {
        guard let session = focusedSession else { return }
        answerQuestion(for: session.id, answer: QuestionPromptResponse(answer: answer),
                       promptID: session.questionPrompt?.id)
    }

    /// Moves the mark to whichever row the hand is pointing at.
    ///
    /// The switcher's ring is what a chosen row already looks like, so pointing
    /// borrows it rather than inventing a second kind of highlight. Pinching
    /// then confirms exactly what the ring is around.
    func pointHand(at reading: FingerCursorReading) {
        guard overlay.isOverlayVisible else { return }

        let ids = islandListSessions.map(\.id)
        guard ids.count > 1 else { return }
        guard let index = FingerAim.rowIndex(normalizedY: reading.position.y, rowCount: ids.count) else {
            return
        }

        let id = ids[index]
        guard switcher.highlightedID != id else { return }
        switcher.point(at: id, sessions: ids)
        playSelectionSound()
    }

    func jumpToFocusedSession() {
        jump(to: focusedSession.flatMap { paseoJumpTarget(for: $0) })
    }

    /// 画面共有の有無と設定から、机を隠すかどうかを決めて反映する。
    ///
    /// 判断は `DesktopCover` が持つ。ここは読んだ場面を渡して、結果を敷くだけ。
    func applyDesktopCover() {
        desktopCover.apply(
            shouldCover: DesktopCover.shouldCover(
                scene: quietScenes.snapshot,
                isEnabled: settings.display.hidesDesktopWhenSharing
            )
        )
    }

    /// 中断カードから戻る。
    ///
    /// 行のタップと違って、押した人は「戻る」としか読めない操作なので、
    /// 「クリックで飛ばない」設定には従わない——従うと、押しても何も起きない
    /// ボタンになる。セッションが既に無ければ黙って何もしない。
    func jumpToSavedSession(id: String) {
        guard let session = state.session(id: id), let target = paseoJumpTarget(for: session),
              target.terminalApp.lowercased() != "unknown" else { return }
        jump(to: target)
    }

    func jumpToSession(_ session: AgentSession) {
        // Only the row tap goes through here. Explicit "go to terminal" buttons
        // call `jump(to:)` directly and stay available either way.
        guard !settings.behaviour.disableClickToJump else { return }

        guard let jumpTarget = paseoJumpTarget(for: session),
              jumpTarget.terminalApp.lowercased() != "unknown" else {
            lastActionMessage = "Cannot jump: terminal app is unknown."
            return
        }
        jump(to: jumpTarget)
    }

    private func paseoJumpTarget(for session: AgentSession) -> JumpTarget? {
        if let child = forwardedQuestionTargets[session.id],
           let target = paseoQuestions.knownBinding(sessionID: child)?.jumpTarget {
            return target
        }
        guard var target = session.jumpTarget else { return nil }
        if target.terminalApp == "Paseo", target.terminalSessionID == nil { target.terminalSessionID = session.id }
        return target
    }

    private func jump(to jumpTarget: JumpTarget?) {
        guard let jumpTarget else {
            lastActionMessage = "No jump target is available yet."
            return
        }

        let shouldDelayForDismissAnimation = isOverlayVisible
        let jumpAction = terminalJumpAction

        dismissOverlayForJump()
        jumpTask?.cancel()
        jumpTask = Task { [weak self] in
            if shouldDelayForDismissAnimation {
                try? await Task.sleep(for: Self.jumpOverlayDismissLeadTime)
            }

            do {
                var target = jumpTarget
                if target.terminalApp == "Paseo" {
                    guard let self, let nativeID = target.terminalSessionID else { throw PaseoQuestionError.expired }
                    let binding = try await self.paseoQuestions.resolveBinding(sessionID: nativeID, agentID: target.paseoAgentID)
                    try Task.checkCancellation()
                    guard let serverID = PaseoServerIdentity.read() else { throw PaseoQuestionError.expired }
                    target = binding.jumpTarget
                    target.paseoServerID = serverID
                    guard target.paseoAgentID != nil, target.paseoServerID != nil else { throw PaseoQuestionError.expired }
                    self.state.apply(.jumpTargetUpdated(JumpTargetUpdated(sessionID: nativeID, jumpTarget: target, timestamp: .now)))
                }
                let resolvedTarget = target
                let result = try await Task.detached(priority: .userInitiated) {
                    try jumpAction(resolvedTarget)
                }.value

                guard !Task.isCancelled else {
                    return
                }

                self?.lastActionMessage = result
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else {
                    return
                }

                self?.lastActionMessage = "Jump failed: \(error.localizedDescription)"
            }
        }
    }

    func approvePermission(for sessionID: String, approved: Bool) {
        approvePermission(for: sessionID, action: approved ? .allowOnce : .deny,
                          expectedRequestID: state.session(id: sessionID)?.permissionRequest?.id)
    }

    /// Sessions blocked on a permission decision right now.
    var pendingApprovalSessions: [AgentSession] {
        surfacedSessions.filter { $0.permissionRequest != nil && $0.phase == .waitingForApproval }
    }

    /// Answers every blocked session the same way.
    ///
    /// Each one still goes through `approvePermission`, so the resolution and
    /// the message the agent receives are identical to answering them one by
    /// one — only the sound is different: one chime for the whole batch,
    /// not one per session, which is what "Allow All" on nine sessions would
    /// otherwise sound like.
    func resolveAllPendingApprovals(_ action: ApprovalAction) {
        let sessions = pendingApprovalSessions.filter { $0.jumpTarget?.terminalApp != "Paseo" }
        for session in sessions {
            approvePermission(for: session.id, action: action, playsSound: false)
        }
        guard !sessions.isEmpty else { return }
        switch action {
        case .deny:
            NotificationSoundService.play(.reject, settings: settings.sound)
        case .allowOnce, .allowWithUpdates, .paseoAction:
            NotificationSoundService.play(.approve, settings: settings.sound)
        }
    }

    // MARK: - Paseo answer followthrough

    private static let paseoDeliveredMessage = "Paseoへ送信しました。再開を確認しています…"
    private static let paseoResumedMessage = "Paseo側の再開を確認しました。"
    func paseoSubmittedAnswer(for sessionID: String, promptID: UUID?) -> PaseoAnswerFollowthrough? {
        guard let promptID else { return nil }
        if let track = paseoAnswerFollowthroughs[sessionID], track.answeredPromptID == promptID {
            return track
        }
        return paseoAnswerFollowthroughs.values.first {
            $0.targetSessionID == sessionID && $0.answeredPromptID == promptID
        }
    }

    private func paseoSDKSubmissionError(_ error: Error, updatedMessage: String) -> String {
        switch error as? PaseoQuestionError {
        case .expired?, .invalidAnswer?, .sending?: updatedMessage
        default: lang.t("decision.paseo.sendFailed")
        }
    }

    private func paseoFollowthroughDisplayID(for sessionID: String) -> String {
        if let parent = forwardedQuestionTargets.first(where: { $0.value == sessionID })?.key {
            return parent
        }
        return sessionID
    }

    private func registerPaseoAnswerSendingTrack(
        displaySessionID: String,
        targetSessionID: String,
        answeredRequestID: String?,
        answeredPromptID: UUID?,
        submittedAt: Date,
        channel: PaseoAnswerChannel
    ) {
        let baselineSession = state.session(id: displaySessionID)?.updatedAt
            ?? state.session(id: targetSessionID)?.updatedAt
            ?? submittedAt
        let track = PaseoAnswerFollowthrough(
            displaySessionID: displaySessionID,
            targetSessionID: targetSessionID,
            answeredRequestID: answeredRequestID,
            answeredPromptID: answeredPromptID,
            channel: channel,
            submittedAt: submittedAt,
            baselineSessionUpdatedAt: baselineSession)
        paseoAnswerSendingTracks[displaySessionID] = (track, nil)
    }

    private func isCurrentPaseoSend(_ sessionID: String, submittedAt: Date) -> Bool {
        paseoAnswerSendingTracks[sessionID]?.track.submittedAt == submittedAt
    }

    private func finishPaseoSend(_ sessionID: String, submittedAt: Date) {
        guard isCurrentPaseoSend(sessionID, submittedAt: submittedAt) else { return }
        paseoAnswerSendingTracks.removeValue(forKey: sessionID)
        paseoSendingSessionIDs.remove(sessionID)
    }

    private func beginPaseoAnswerFollowthrough(
        displaySessionID: String,
        permissionApproved: Bool? = nil,
        submittedAt: Date,
        deliveredMessage: String,
        playsSound: Bool,
        approvedSound: Bool?
    ) {
        guard let sending = paseoAnswerSendingTracks[displaySessionID],
              sending.track.submittedAt == submittedAt else { return }
        var track = sending.track
        track.permissionApproved = permissionApproved
        track.deadline = .now.addingTimeInterval(PaseoAnswerFollowthrough.confirmationTimeout)
        paseoAnswerFollowthroughs[displaySessionID] = track
        paseoConfirmingResumeSessionIDs.insert(displaySessionID)
        paseoSuccesses[displaySessionID] = deliveredMessage
        paseoErrors.removeValue(forKey: displaySessionID)
        lastActionMessage = deliveredMessage
        if playsSound {
            if let approvedSound {
                NotificationSoundService.play(approvedSound ? .approve : .reject, settings: settings.sound)
            } else {
                NotificationSoundService.play(.confirm, settings: settings.sound)
            }
        }
        if let evidence = sending.evidence {
            completePaseoFollowthrough(displaySessionID: displaySessionID, evidence: evidence)
        } else {
            startPaseoFollowthroughWatch()
        }
    }

    private func startPaseoFollowthroughWatch() {
        guard paseoFollowthroughWatchTask == nil else { return }
        paseoFollowthroughWatchTask = Task { [weak self] in
            guard let self else { return }
            defer { self.paseoFollowthroughWatchTask = nil }
            while !Task.isCancelled, let nextDeadline = self.paseoConfirmingResumeSessionIDs
                .compactMap({ self.paseoAnswerFollowthroughs[$0]?.deadline }).min() {
                let interval = max(0.1, nextDeadline.timeIntervalSinceNow)
                try? await Task.sleep(for: .seconds(min(3, interval)))
                self.expireUnconfirmedPaseoFollowthroughs()
            }
        }
    }

    func expireUnconfirmedPaseoFollowthroughs(at now: Date = .now) {
        let expired = paseoConfirmingResumeSessionIDs.filter {
            paseoAnswerFollowthroughs[$0].map { now >= $0.deadline } ?? false
        }
        guard !expired.isEmpty else { return }
        for id in expired {
            guard let track = paseoAnswerFollowthroughs[id] else { continue }
            paseoConfirmingResumeSessionIDs.remove(id)
            paseoSuccesses.removeValue(forKey: id)
            let current = state.session(id: id)
            if let promptID = track.answeredPromptID,
               current?.permissionRequest?.id == promptID || current?.questionPrompt?.id == promptID {
                lastActionMessage = lang.t("decision.paseo.resumeUnconfirmed")
            }
        }
        synchronizeSelection()
        refreshOverlayPlacementIfVisible()
    }

    private func notePaseoFollowthroughEvent(_ event: AgentEvent) {
        for (displayID, track) in paseoAnswerFollowthroughs {
            guard let evidence = PaseoAnswerProgress.evidence(from: event, submission: track) else { continue }
            completePaseoFollowthrough(displaySessionID: displayID, evidence: evidence)
        }
        for (displayID, sending) in paseoAnswerSendingTracks
            where sending.evidence == nil && paseoAnswerFollowthroughs[displayID]?.submittedAt != sending.track.submittedAt {
            guard let evidence = PaseoAnswerProgress.evidence(from: event, submission: sending.track) else { continue }
            paseoAnswerSendingTracks[displayID]?.evidence = evidence
        }
    }

    private func completePaseoFollowthrough(displaySessionID: String, evidence: PaseoResumeEvidence) {
        guard let track = paseoAnswerFollowthroughs.removeValue(forKey: displaySessionID) else { return }
        paseoConfirmingResumeSessionIDs.remove(displaySessionID)
        let current = state.session(id: displaySessionID)
        if let id = track.answeredPromptID, current?.permissionRequest?.id == id,
           let approved = track.permissionApproved {
            let resolution: PermissionResolution = approved
                ? .allowOnce()
                : .deny(message: "Paseoの要求を拒否しました。", interrupt: false)
            state.resolvePermission(sessionID: displaySessionID, resolution: resolution)
        } else if let id = track.answeredPromptID, current?.questionPrompt?.id == id {
            state.apply(.actionableStateResolved(ActionableStateResolved(
                sessionID: displaySessionID,
                summary: Self.paseoResumedMessage,
                timestamp: .now)))
        }
        if forwardedQuestionTargets[displaySessionID] != nil {
            refreshForwardedPaseoQuestions()
        }
        lastActionMessage = Self.paseoResumedMessage
        if state.session(id: displaySessionID)?.phase.requiresAttention != true {
            paseoSuccesses[displaySessionID] = Self.paseoResumedMessage
            dismissNotificationSurfaceIfPresent(for: displaySessionID)
        } else {
            paseoSuccesses.removeValue(forKey: displaySessionID)
        }
        synchronizeSelection()
        refreshOverlayPlacementIfVisible()
        refreshSustainedCamera()
        _ = evidence
    }

    /// Blocks submit()-driven `onRequestsChange` from dropping the island card before
    /// followthrough is registered, without hiding a newer pending request.
    private func shouldSuppressPaseoPendingClearWhileSending(
        targetSessionID: String,
        previous: PaseoPendingRequest
    ) -> Bool {
        let displayID = paseoFollowthroughDisplayID(for: targetSessionID)
        guard let sending = paseoAnswerSendingTracks[displayID]?.track,
              paseoAnswerFollowthroughs[displayID]?.submittedAt != sending.submittedAt else { return false }
        if sending.answeredRequestID == previous.requestID { return true }
        let previousPromptID = previous.question?.prompt.id ?? previous.permission?.id
        return previousPromptID != nil && sending.answeredPromptID == previousPromptID
    }

    /// - Parameter playsSound: False when called from `resolveAllPendingApprovals`,
    ///   which plays one sound for the whole batch instead of one per session.
    func approvePermission(for sessionID: String, action: ApprovalAction, playsSound: Bool = true, expectedRequestID: UUID? = nil) {
        guard let session = state.session(id: sessionID) else {
            return
        }

        guard paseoSubmittedAnswer(for: sessionID, promptID: session.permissionRequest?.id) == nil else { return }

        if let expectedRequestID, session.permissionRequest?.id != expectedRequestID {
            paseoErrors[sessionID] = "要求が更新されました。表示を確認して回答してください。"
            return
        }
        if let pending = paseoQuestions.requests[sessionID], pending.permission != nil {
            guard session.permissionRequest?.paseoContext?.requestID == pending.requestID else {
                // 別経路（フック）の要求がカードを上書きしたまま、Paseo 側は変わらず
                // onRequestsChange も来ないことがある。表示を差し替えないと、何度押しても
                // ここで止まり続ける。送らずに最新の要求を見せ、もう一度押してもらう。
                if let permission = pending.permission {
                    state.apply(.permissionRequested(PermissionRequested(sessionID: sessionID, request: permission, timestamp: .now)))
                }
                paseoErrors[sessionID] = "要求が更新されました。表示を確認して回答してください。"
                return
            }
            guard paseoSendingSessionIDs.insert(sessionID).inserted else { return }
            paseoErrors.removeValue(forKey: sessionID)
            let submittedAt = Date()
            registerPaseoAnswerSendingTrack(
                displaySessionID: sessionID,
                targetSessionID: sessionID,
                answeredRequestID: pending.requestID,
                answeredPromptID: pending.permission?.id,
                submittedAt: submittedAt,
                channel: .paseoSDK)
            Task { [weak self] in
                guard let self else { return }
                defer { self.finishPaseoSend(sessionID, submittedAt: submittedAt) }
                do {
                    let resolution = try await self.paseoQuestions.approve(sessionID: sessionID, requestID: pending.requestID, action: action)
                    _ = self.bridgeServer.resolveMatchingPaseoHook(pending, resolution: resolution)
                    guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt),
                          self.state.session(id: sessionID)?.permissionRequest?.id == pending.permission?.id else { return }
                    let delivered = resolution.isApproved
                        ? "Paseoへ許可を送信しました。再開を確認しています…"
                        : "Paseoへ拒否を送信しました。再開を確認しています…"
                    self.beginPaseoAnswerFollowthrough(
                        displaySessionID: sessionID,
                        permissionApproved: resolution.isApproved,
                        submittedAt: submittedAt,
                        deliveredMessage: delivered,
                        playsSound: playsSound,
                        approvedSound: resolution.isApproved)
                    await self.paseoQuestions.poll()
                    self.dismissNotificationSurfaceIfPresent(for: sessionID)
                    self.synchronizeSelection()
                    self.refreshOverlayPlacementIfVisible()
                    self.refreshSustainedCamera()
                } catch {
                    guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt),
                          self.state.session(id: sessionID)?.permissionRequest?.id == pending.permission?.id else { return }
                    self.paseoErrors[sessionID] = self.paseoSDKSubmissionError(
                        error, updatedMessage: "要求が更新されました。表示を確認して回答してください。")
                    self.lastActionMessage = self.paseoErrors[sessionID] ?? ""
                    await self.paseoQuestions.poll()
                }
            }
            return
        }
        if session.jumpTarget?.terminalApp == "Paseo",
           session.permissionRequest?.paseoContext != nil || !bridgeServer.hasLivePendingHook(sessionID: sessionID) {
            paseoErrors[sessionID] = "Paseoの要求が更新されました。Paseoでこの会話を開いて確認してください。"
            return
        }
        // Preserve genuine hook-only approvals; never synthesize a provider action.
        if case .paseoAction = action {
            if session.jumpTarget?.terminalApp == "Paseo" { paseoErrors[sessionID] = "この追加操作はPaseoから提示されていません。" }
            return
        }
        let resolution: PermissionResolution
        let message: String

        switch action {
        case .deny:
            resolution = .deny(message: "Permission denied in Open Island.", interrupt: false)
            message = "Denying permission for \(session.title)."
        case .allowOnce:
            resolution = .allowOnce()
            message = "Approving permission for \(session.title)."
        case .paseoAction:
            return
        case let .allowWithUpdates(updates):
            if session.jumpTarget?.terminalApp == "Paseo",
               !updates.allSatisfy({ session.permissionRequest?.suggestedUpdates.contains($0) == true }) { return }
            resolution = .allowOnce(updatedPermissions: updates)
            message = "Always allowing for \(session.title)."
        }

        sendHookAnswer(.resolvePermission(sessionID: session.id, resolution: resolution, expectedRequestID: session.permissionRequest?.id), sessionID: sessionID,
                       expectedID: session.permissionRequest?.id, isQuestion: false) { [weak self] in
            guard let self else { return }
            self.state.resolvePermission(sessionID: sessionID, resolution: resolution)
            self.lastActionMessage = message
            if playsSound { NotificationSoundService.play(resolution.isApproved ? .approve : .reject, settings: self.settings.sound) }
        }
    }

    func dismissSession(_ sessionID: String) {
        state.dismissSession(id: sessionID)
        dismissNotificationSurfaceIfPresent(for: sessionID)
        synchronizeSelection()
        refreshSustainedCamera()
    }

    func answerQuestion(for sessionID: String, answer: QuestionPromptResponse, promptID: UUID? = nil) {
        guard let session = state.session(id: sessionID) else {
            return
        }

        guard paseoSubmittedAnswer(for: sessionID, promptID: session.questionPrompt?.id) == nil else { return }

        if let promptID, session.questionPrompt?.id != promptID {
            paseoErrors[sessionID] = "質問が更新されました。表示を確認して回答してください。"
            return
        }
        let targetSessionID = forwardedQuestionTargets[sessionID] ?? sessionID
        if let request = paseoQuestions.requests[targetSessionID], let pending = request.question {
            guard session.questionPrompt?.id == pending.prompt.id else {
                paseoErrors[sessionID] = "質問が更新されました。表示を確認して回答してください。"
                return
            }
            guard paseoSendingSessionIDs.insert(sessionID).inserted else { return }
            paseoErrors.removeValue(forKey: sessionID)
            let submittedAt = Date()
            registerPaseoAnswerSendingTrack(
                displaySessionID: sessionID,
                targetSessionID: targetSessionID,
                answeredRequestID: request.requestID,
                answeredPromptID: pending.prompt.id,
                submittedAt: submittedAt,
                channel: .paseoSDK)
            Task { [weak self] in
                guard let self else { return }
                defer { self.finishPaseoSend(sessionID, submittedAt: submittedAt) }
                do {
                    try await self.paseoQuestions.answer(sessionID: targetSessionID, promptID: pending.prompt.id, response: answer)
                    _ = self.bridgeServer.resolveMatchingPaseoHook(request, answer: answer)
                    guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt),
                          self.state.session(id: sessionID)?.questionPrompt?.id == pending.prompt.id else { return }
                    self.beginPaseoAnswerFollowthrough(
                        displaySessionID: sessionID,
                        submittedAt: submittedAt,
                        deliveredMessage: "Paseoへ回答を送信しました。再開を確認しています…",
                        playsSound: true,
                        approvedSound: nil)
                    self.dismissNotificationSurfaceIfPresent(for: sessionID)
                    self.refreshForwardedPaseoQuestions()
                    await self.paseoQuestions.poll()
                    self.synchronizeSelection()
                    self.refreshOverlayPlacementIfVisible()
                    self.refreshSustainedCamera()
                } catch {
                    guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt),
                          self.state.session(id: sessionID)?.questionPrompt?.id == pending.prompt.id else { return }
                    self.paseoErrors[sessionID] = self.paseoSDKSubmissionError(
                        error, updatedMessage: "質問が更新されました。表示を確認して回答してください。")
                    self.lastActionMessage = self.paseoErrors[sessionID] ?? ""
                    await self.paseoQuestions.poll()
                }
            }
            return
        }
        if session.jumpTarget?.terminalApp == "Paseo",
           paseoSDKQuestionPromptIDs[sessionID] == session.questionPrompt?.id || !bridgeServer.hasLivePendingHook(sessionID: sessionID) {
            paseoErrors[sessionID] = "Paseoの要求が見つかりません。Paseoでこの会話を開いて確認してください。"
            return
        }

        sendHookAnswer(.answerQuestion(sessionID: session.id, response: answer, expectedRequestID: session.questionPrompt?.id), sessionID: sessionID,
                       expectedID: session.questionPrompt?.id, isQuestion: true) { [weak self] in
            guard let self else { return }
            self.state.answerQuestion(sessionID: sessionID, response: answer)
            NotificationSoundService.play(.confirm, settings: self.settings.sound)
            self.lastActionMessage = "Sending answer for \(session.title)."
        }
    }

    private func sendHookAnswer(_ command: BridgeCommand, sessionID: String, expectedID: UUID?,
                                isQuestion: Bool, onSuccess: @escaping () -> Void) {
        guard paseoSendingSessionIDs.insert(sessionID).inserted else { return }
        paseoErrors.removeValue(forKey: sessionID)
        let targetSessionID = forwardedQuestionTargets[sessionID] ?? sessionID
        let submittedAt = Date()
        registerPaseoAnswerSendingTrack(
            displaySessionID: sessionID,
            targetSessionID: targetSessionID,
            answeredRequestID: nil,
            answeredPromptID: expectedID,
            submittedAt: submittedAt,
            channel: .claudeHook)
        Task { [weak self] in
            guard let self else { return }
            defer { self.finishPaseoSend(sessionID, submittedAt: submittedAt) }
            do {
                let response: BridgeResponse?
                if let hookAnswerSender {
                    response = try await hookAnswerSender(command)
                } else {
                    response = try await Task.detached(priority: .userInitiated) {
                        try BridgeCommandClient(socketURL: BridgeSocketLocation.currentURL()).send(command)
                    }.value
                }
                guard response == .acknowledged else { throw BridgeTransportError.notConnected }
                guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt) else { return }
                let current = self.state.session(id: sessionID)
                let currentID = isQuestion ? current?.questionPrompt?.id : current?.permissionRequest?.id
                // Bridge events can already have resolved the card before the ack arrives.
                guard currentID == nil || currentID == expectedID else {
                    self.paseoErrors[sessionID] = "要求が更新されました。表示を確認して回答してください。"
                    return
                }
                if current?.jumpTarget?.terminalApp == "Paseo" {
                    let permissionApproved: Bool?
                    if case let .resolvePermission(_, resolution, _) = command {
                        permissionApproved = resolution.isApproved
                    } else {
                        permissionApproved = nil
                    }
                    self.beginPaseoAnswerFollowthrough(
                        displaySessionID: sessionID,
                        permissionApproved: permissionApproved,
                        submittedAt: submittedAt,
                        deliveredMessage: isQuestion
                            ? "回答を送信しました。再開を確認しています…"
                            : Self.paseoDeliveredMessage,
                        playsSound: false,
                        approvedSound: nil)
                } else {
                    onSuccess()
                }
                self.dismissNotificationSurfaceIfPresent(for: sessionID)
                self.synchronizeSelection()
                self.refreshOverlayPlacementIfVisible()
                self.refreshSustainedCamera()
            } catch {
                guard self.isCurrentPaseoSend(sessionID, submittedAt: submittedAt) else { return }
                let current = self.state.session(id: sessionID)
                let currentID = isQuestion ? current?.questionPrompt?.id : current?.permissionRequest?.id
                guard currentID == expectedID else { return }
                self.paseoErrors[sessionID] = current?.jumpTarget?.terminalApp == "Paseo"
                    && (self.hookAnswerSender != nil || self.bridgeServer.hasLivePendingHook(sessionID: sessionID))
                    ? self.lang.t("decision.paseo.sendFailed")
                    : "回答先が切断されたか要求が更新されました。会話を開いて確認してください。"
                self.lastActionMessage = self.paseoErrors[sessionID] ?? ""
            }
        }
    }

    func replyToSession(_ session: AgentSession, text: String) {
        NotificationSoundService.play(.confirm, settings: settings.sound)
        dismissNotificationSurfaceIfPresent(for: session.id)
        synchronizeSelection()
        refreshOverlayPlacementIfVisible()

        lastActionMessage = "Sending reply to \(session.title)…"

        Task { [weak self] in
            let success = await Task.detached(priority: .userInitiated) {
                TerminalTextSender.send(text, to: session)
            }.value

            self?.lastActionMessage = success
                ? "Sent reply to \(session.title)."
                : "Failed to send reply to \(session.title)."
        }
    }


    func applyTrackedEvent(
        _ event: AgentEvent,
        updateLastActionMessage: Bool = true,
        ingress: TrackedEventIngress = .bridge
    ) {
        if case .bridge = ingress {
            switch event {
            case let .permissionRequested(payload):
                if let pending = paseoQuestions.requests[payload.sessionID],
                   pending.toolUseID != nil, pending.toolUseID == payload.request.toolUseID,
                   pending.name == payload.request.toolName, bridgeServer.hasMatchingPaseoHook(pending) { return }
            case let .questionAsked(payload):
                if let pending = paseoQuestions.requests[payload.sessionID], bridgeServer.hasMatchingPaseoHook(pending) { return }
            default: break
            }
        }
        // A card can stop waiting without anyone answering it — the agent gives
        // up, the session ends, a rule answers it silently. This function
        // returns early on several of those paths, and every one of them leaves
        // the camera running if it is not re-checked. `defer` so the answer is
        // the same whichever way the function ends.
        //
        // Deliberately at the end rather than beside `state.apply`: reading the
        // session list mid-flight caches a view of it that the rest of this
        // function then invalidates.
        defer { refreshSustainedCamera() }

        // Snapshot whether this session was already completed before applying
        // the event. Used to suppress duplicate/stale completion notifications
        // (e.g. rollout watcher re-discovering an old completion on startup,
        // or producing a duplicate sessionCompleted that races with the bridge).
        let wasAlreadyCompleted: Bool = {
            guard case let .sessionCompleted(payload) = event else { return false }
            return state.session(id: payload.sessionID)?.phase == .completed
        }()

        // Guard: don't let rollout events downgrade a session from completed
        // back to running. The bridge's sessionCompleted is authoritative; the
        // rollout watcher may have read the JSONL before task_complete was
        // flushed, producing a stale activityUpdated(phase: .running).
        if ingress == .rollout,
           case let .activityUpdated(payload) = event,
           payload.phase == .running,
           state.session(id: payload.sessionID)?.phase == .completed {
            return
        }

        state.apply(event)
        notePaseoFollowthroughEvent(event)
        reconcileIslandSurfaceAfterStateChange()
        if case .bridge = ingress {
            monitoring.markSessionAttached(for: event)
            monitoring.markSessionProcessAlive(for: event)
        }
        synchronizeSelection()
        discovery.refreshCodexRolloutTracking()
        refreshOverlayPlacementIfVisible()
        discovery.scheduleCodexSessionPersistence()
        discovery.scheduleClaudeSessionPersistence()
        discovery.scheduleOpenCodeSessionPersistence()
        discovery.scheduleCursorSessionPersistence()

        // A request the user has standing instructions for is answered here and
        // goes no further — no card, no sound, no push to the Watch. Being told
        // about a decision already made is the noise the rule was written to end.
        let paseoEventID: String? = {
            switch event {
            case let .sessionStarted(payload): return payload.sessionID
            case let .permissionRequested(payload): return payload.sessionID
            case let .questionAsked(payload): return payload.sessionID
            case let .activityUpdated(payload): return payload.sessionID
            case let .sessionCompleted(payload): return payload.sessionID
            case let .jumpTargetUpdated(payload): return payload.sessionID
            case let .sessionMetadataUpdated(payload): return payload.sessionID
            case let .claudeSessionMetadataUpdated(payload): return payload.sessionID
            case let .geminiSessionMetadataUpdated(payload): return payload.sessionID
            case let .openCodeSessionMetadataUpdated(payload): return payload.sessionID
            case let .cursorSessionMetadataUpdated(payload): return payload.sessionID
            case let .actionableStateResolved(payload): return payload.sessionID
            }
        }()
        if let id = paseoEventID, state.session(id: id)?.jumpTarget?.terminalApp == "Paseo" {
            if state.session(id: id)?.jumpTarget?.paseoAgentID == nil {
                schedulePaseoBindingLookup(sessionID: id)
            }
            if paseoLookupSessionIDs.contains(id) {
                if case .permissionRequested = event { paseoDeferredEvents[id] = event }
                if case .questionAsked = event { paseoDeferredEvents[id] = event }
                return
            }
            if delegatedSessionIDs.contains(id) { return }
        }
        if let id = paseoEventID, delegatedSessionIDs.contains(id) { return }
        if autoAnsweredPermission(for: event) {
            return
        }

        // A finished session is one more unit of work done, which is the number
        // mitama's scoreboard is built on. Counted once, on the transition —
        // `wasAlreadyCompleted` filters the rediscovery of old sessions at launch.
        if case let .sessionCompleted(payload) = event,
           !wasAlreadyCompleted,
           let session = state.session(id: payload.sessionID) {
            mitamaFeed.record(session)
        }
        if case .sessionCompleted = event, !wasAlreadyCompleted {
            recordCompletionForLevel(event)
        }

        let eventSessionID: String? = {
            switch event {
            case let .sessionStarted(p): return p.sessionID
            case let .activityUpdated(p): return p.sessionID
            case let .permissionRequested(p): return p.sessionID
            case let .questionAsked(p): return p.sessionID
            case let .sessionCompleted(p): return p.sessionID
            case let .jumpTargetUpdated(p): return p.sessionID
            case let .sessionMetadataUpdated(p): return p.sessionID
            case let .claudeSessionMetadataUpdated(p): return p.sessionID
            case let .geminiSessionMetadataUpdated(p): return p.sessionID
            case let .openCodeSessionMetadataUpdated(p): return p.sessionID
            case let .cursorSessionMetadataUpdated(p): return p.sessionID
            case let .actionableStateResolved(p): return p.sessionID
            }
        }()
        let eventSession = eventSessionID.flatMap { state.session(id: $0) }

        // Mirror prompts to mitama so the iPhone can answer them too.
        remoteRelay.notifyEvent(event, session: eventSession)

        // Push relevant events to the Watch/iPhone via the relay
        if let relay = watchRelay {
            relay.notifyEvent(event, session: eventSession)
        }

        if updateLastActionMessage {
            lastActionMessage = describe(event)
        }

        playSoundIfRaisedOutsideACard(for: event)
        presentCompletionBannerIfWanted(for: event)

        if let surface = IslandSurface.notificationSurface(for: event),
           shouldNotify(about: event) {
            scheduleNotificationSurfacePresentationIfNeeded(
                surface,
                wasAlreadyCompleted: wasAlreadyCompleted,
                ingress: ingress
            )
        }
    }

    // MARK: Completion banner

    let completionBanner = CompletionBannerController()
    /// The session whose completion just crossed into a new level, read by the
    /// banner that announces it.
    @ObservationIgnored var pendingLevelUp: (sessionID: String, level: Int)?

    /// Announces a finished session in the middle of the screen.
    ///
    /// Deliberately silent: `taskComplete` already plays from the notification
    /// card path, and two sounds for one event reads as a bug.
    /// Whether this finished session gets a banner.
    ///
    /// One predicate for both decisions — showing the banner, and holding back
    /// the panel that would otherwise duplicate it. Two copies of this rule
    /// would eventually disagree and bring back the double announcement.
    private func completionBannerApplies(to payload: SessionCompleted) -> Bool {
        settings.display.completionBanner
            && payload.isInterrupt != true
            && !quietScenes.shouldStayQuiet(under: settings.behaviour)
            && state.session(id: payload.sessionID) != nil
    }

    private func presentCompletionBannerIfWanted(for event: AgentEvent) {
        guard case let .sessionCompleted(payload) = event,
              completionBannerApplies(to: payload),
              let session = state.session(id: payload.sessionID) else {
            return
        }

        completionBanner.present(
            CompletionBannerContent(
                sessionID: session.id,
                title: session.spotlightWorkspaceName,
                agentName: session.tool.displayName,
                duration: CompletionDurationFormatter.string(
                    for: payload.timestamp.timeIntervalSince(session.firstSeenAt)
                ),
                level: IslandLevel.level(forCompletions: completedSessionCount),
                leveledUp: pendingLevelUp.map { $0.sessionID == session.id } ?? false
            ),
            on: overlay.overlayPanelController.currentOverlayScreen,
            onOpen: { [weak self] sessionID in
                self?.openCompletionSummary(for: sessionID)
            }
        )
    }

    /// Opens the island on the session the banner is announcing.
    ///
    /// The banner says *that* it finished; the panel says what it did. Keeping
    /// the second behind a click is what stops a finished session from taking
    /// over the screen on its own.
    func openCompletionSummary(for sessionID: String) {
        guard state.session(id: sessionID) != nil else {
            // Nothing to open. Take the banner away rather than leaving an
            // announcement that leads nowhere.
            completionBanner.dismiss()
            return
        }

        // The panel starts opening while the banner is still travelling up into
        // the notch, so the two overlap instead of following one another.
        selectedSessionID = sessionID
        overlay.notchOpen(
            reason: .notification,
            surface: .sessionList(actionableSessionID: sessionID)
        )
        completionBanner.dismissHandingOff()
    }

    /// Sounds for the moments that never open a card.
    ///
    /// Approvals, questions and completions chime from the card that presents
    /// them. These two have no card, so they are raised here — and only when a
    /// scene the user marked quiet is not in effect, so one route cannot end up
    /// louder than the other.
    private func playSoundIfRaisedOutsideACard(for event: AgentEvent) {
        guard !quietScenes.shouldStayQuiet(under: settings.behaviour) else { return }
        switch event {
        case .sessionStarted:
            NotificationSoundService.play(.sessionStart, settings: settings.sound)
        case let .activityUpdated(payload) where payload.isCompacting:
            NotificationSoundService.play(.contextLimit, settings: settings.sound)
        default:
            break
        }
    }

    /// Whether this event is worth interrupting the user for.
    ///
    /// Approvals and questions always are — nothing proceeds until they answer.
    /// A finished session is only worth a panel if they asked for that.
    private func shouldNotify(about event: AgentEvent) -> Bool {
        // Focus, a locked screen and a shared screen suppress the panel only.
        // The Watch relay still fires: a locked Mac is exactly when the wrist is
        // the surface that works.
        if quietScenes.shouldStayQuiet(under: settings.behaviour) { return false }
        switch event {
        case let .sessionCompleted(payload):
            // The banner and the card used to arrive together for the same
            // finished session: an announcement under the notch, and the notch
            // opening behind it with the summary. One event, two things to
            // dismiss. The banner is the announcement now, and opening it is
            // what brings up the summary.
            if completionBannerApplies(to: payload) { return false }
            return settings.behaviour.expandOnCompletion
        default:
            return true
        }
    }

    private let idleCleanupTimerBox = RepeatingTimerBox()

    // MARK: Custom sounds

    private let customSounds = CustomSoundLibrary(directory: CustomSoundLibrary.defaultDirectory())

    /// Bumped after an import or a removal so the settings list redraws.
    private var customSoundsRevision = 0

    var customSoundNames: [String] {
        _ = customSoundsRevision
        return customSounds.soundNames()
    }

    func importCustomSounds() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK else { return }

        do {
            let imported = try customSounds.importSounds(from: panel.urls)
            customSoundsRevision += 1
            lastActionMessage = imported.isEmpty
                ? lang.t("settings.sound.import.none")
                : lang.t("settings.sound.import.done")
                    .replacingOccurrences(of: "{count}", with: "\(imported.count)")
        } catch {
            lastActionMessage = error.localizedDescription
        }
    }

    /// Whether the one-time introduction still has to run.
    ///
    /// A Mac that already has hooks installed is not a first launch even if this
    /// copy of the app has never run — `migrateFromLegacyStateIfNeeded` marks it
    /// completed, so an existing user is never shown an introduction.
    var needsOnboarding: Bool { !firstLaunchCompleted }

    func completeOnboarding() {
        firstLaunchCompleted = true
        closeOnboardingWindow?()
    }

    var closeOnboardingWindow: (() -> Void)?
    var presentOnboarding: (() -> Void)?

    /// The agents actually present on this Mac, for the detection screen.
    var installedAgentDisplayNames: [String] {
        hooks.intentStore.installedAgents().map(\.displayName)
    }

    // MARK: Keyboard

    /// Nil during a harness run: registering process-global hot keys from a
    /// screenshot process would take them away from the real app.
    private(set) var panelHotkeys: PanelHotkeyCoordinator?

    /// Reveals each button's letter while the modifier is held.
    let shortcutHints = ShortcutHintMonitor()

    // MARK: Switcher

    private(set) var switcher = SwitcherState()

    /// The sessions the switcher cycles through, in the order they are shown.
    private var switcherSessionIDs: [String] {
        islandListSessions.map(\.id)
    }

    /// One press of the switcher key: opens it, or moves along if already open.
    func toggleSwitcher(reversed: Bool) {
        let ids = switcherSessionIDs
        guard ids.count > 1 else {
            switcher.cancel()
            panelHotkeys?.switcherDidDeactivate()
            overlay.notchOpen(reason: .switcher)
            return
        }

        if switcher.isActive {
            switcher.advance(sessions: ids, reversed: reversed)
        } else {
            switcher.open(
                sessions: ids,
                current: activeIslandCardSession?.id ?? ids.first,
                at: .now,
                reversed: reversed
            )
            overlay.notchOpen(reason: .switcher)
        }
        panelHotkeys?.switcherDidActivate()
    }

    /// The modifier came up. A hold ends in a jump; a tap leaves the list open
    /// so the arrow keys can be used instead.
    func switcherModifierReleased() {
        guard let targetID = switcher.modifierReleased(at: .now) else { return }
        finishSwitcher(jumpingTo: targetID)
    }

    func switcherMoveSelection(reversed: Bool) {
        switcher.moveSelection(sessions: switcherSessionIDs, reversed: reversed)
        playSelectionSound()
    }

    func switcherConfirm() {
        guard let targetID = switcher.confirm() else { return }
        finishSwitcher(jumpingTo: targetID)
    }

    func switcherCancel() {
        switcher.cancel()
        panelHotkeys?.switcherDidDeactivate()
        overlay.notchClose()
    }

    private func finishSwitcher(jumpingTo sessionID: String) {
        panelHotkeys?.switcherDidDeactivate()
        overlay.notchClose()
        guard let session = state.session(id: sessionID) else { return }
        jump(to: paseoJumpTarget(for: session))
    }

    private func startPanelHotkeys() {
        shortcutHints.start(modifier: settings.shortcuts.modifier)
        shortcutHints.onModifierReleased = { [weak self] in
            self?.switcherModifierReleased()
        }
        let coordinator = PanelHotkeyCoordinator(
            registrar: CarbonHotkeyController(),
            settings: settings.shortcuts
        )
        coordinator.onOpenMitamaOS = { [weak self] in
            self?.openMitamaHub()
        }
        coordinator.manualOnly = settings.behaviour.manualOnly
        coordinator.onToggleIsland = { [weak self] in self?.toggleOverlay() }
        coordinator.onAction = { [weak self] action in
            self?.performShortcut(action)
        }
        coordinator.onSwitcherKey = { [weak self] reversed in
            self?.toggleSwitcher(reversed: reversed)
        }
        coordinator.onSwitcherNavigate = { [weak self] reversed in
            self?.switcherMoveSelection(reversed: reversed)
        }
        coordinator.onSwitcherConfirm = { [weak self] in
            self?.switcherConfirm()
        }
        coordinator.onSwitcherCancel = { [weak self] in
            self?.switcherCancel()
        }
        coordinator.onTouchlessActivation = { [weak self] in
            self?.beginTouchlessActivation()
        }
        coordinator.touchlessActivationEnabled = settings.cameraGesture.isEnabled
        // Down opens, up closes. The same window accepts either, so the island
        // can be dismissed the way it was summoned rather than reaching for the
        // keyboard to undo a gesture.
        cameraActivation.onGesture = { [weak self] direction in
            guard let self else { return }
            // 練習中は島を動かさない。当たったことだけを見せる。
            guard !gestureRehearsal.isRunning else {
                gestureRehearsal.record(direction == .down ? .swipeDown : .swipeUp)
                return
            }
            switch direction {
            case .down: notchOpen(reason: .handGesture)
            case .up: notchClose()
            }
        }
        // A held palm answers whatever is being asked. With nothing being
        // asked it plays the login sequence instead — the one thing the hand
        // can start on its own, and the reason the camera may be held open at
        // all when no card is waiting.
        cameraActivation.onPalmHeld = { [weak self] in
            guard let self, !voiceAnswer.isRunning else { return }
            guard !gestureRehearsal.isRunning else {
                gestureRehearsal.record(.palm)
                return
            }
            if voiceAnswerTarget != nil {
                beginVoiceAnswer()
            } else if settings.display.playsLinkstart {
                playLinkstart()
            }
        }
        // 差した先の行に印を移す。指の縦位置だけを使う——一覧は1列で、
        // 横に何かを選ぶものが無い。
        cameraActivation.onPointing = { [weak self] reading in
            guard let self else { return }
            guard !gestureRehearsal.isRunning else {
                gestureRehearsal.record(.pointing)
                return
            }
            pointHand(at: reading)
        }
        // つまむ＝決定。差している行があればそれを、無ければ今の行を開く。
        // 島が閉じているときは、まず開いてから決める段にする（閉じたまま
        // 「決定」だけ起きても、何を決めたのか本人に見えない）。
        cameraActivation.onPinch = { [weak self] in
            guard let self else { return }
            guard !gestureRehearsal.isRunning else {
                gestureRehearsal.record(.pinch)
                return
            }
            guard overlay.isOverlayVisible else {
                notchOpen(reason: .handGesture)
                return
            }
            if switcher.isActive {
                switcherConfirm()
            } else {
                jumpToFocusedSession()
            }
        }
        cameraActivation.onStatus = { [weak self] status in
            guard let status else { return }
            self?.present(notice: status)
        }
        coordinator.voiceAnswerEnabled = settings.voiceCommand.isEnabled
        coordinator.onVoiceAnswer = { [weak self] in
            self?.beginVoiceAnswer()
        }
        coordinator.linkstartEnabled = settings.display.playsLinkstart
        coordinator.onLinkstart = { [weak self] in self?.playLinkstart() }
        coordinator.clipboardOpenEnabled = settings.clipboard.enabled
        coordinator.onOpenClipboard = { [weak self] in self?.notchOpen(reason: .click, surface: .clipboard) }
        // Saving and showing are one gesture: the island opening on the card
        // is the receipt. Without it the key is indistinguishable from a key
        // that did nothing, which is the worst thing a "you can leave now"
        // shortcut can be.
        coordinator.onSaveFocusCard = { [weak self] in
            Task { @MainActor in
                await self?.saveInterruptionCard()
                self?.notchOpen(reason: .click, surface: .focusCard)
            }
        }

        voiceAnswer.onIntent = { [weak self] intent, heard in
            self?.apply(intent, heard: heard)
        }
        voiceAnswer.onStatus = { [weak self] status in
            guard let status else { return }
            self?.present(notice: status)
        }
        coordinator.startPersistentBindings()
        panelHotkeys = coordinator
    }

    /// Applies a shortcut to whatever the panel is currently asking about.
    ///
    /// Falls back to the first session waiting on the user when no card is
    /// showing, so ⌃Y works from a list as well as from a card.
    func performShortcut(_ action: PanelShortcutAction) {
        if action == .jumpToTerminal {
            guard let session = focusedSession else { return }
            jump(to: paseoJumpTarget(for: session))
            return
        }
        guard let session = activeIslandCardSession ?? pendingApprovalSessions.first else { return }

        switch action {
        case .approve:
            approvePermission(for: session.id, action: .allowOnce, expectedRequestID: session.permissionRequest?.id)
        case .deny:
            approvePermission(for: session.id, action: .deny, expectedRequestID: session.permissionRequest?.id)
        case .alwaysAllow:
            approvePermission(for: session.id, action: alwaysAllowAction(for: session), expectedRequestID: session.permissionRequest?.id)
        case .acceptEdits:
            approvePermission(for: session.id, action: modeAction(.acceptEdits, for: session), expectedRequestID: session.permissionRequest?.id)
        case .skipPermissions:
            approvePermission(for: session.id, action: modeAction(.bypassPermissions, for: session), expectedRequestID: session.permissionRequest?.id)
        case .jumpToTerminal:
            break
        }
    }

    /// The update the agent offered for "always allow", if it offered one.
    /// Without it there is nothing to remember, so this falls back to one-off
    /// approval rather than claiming a permission was stored.
    private func alwaysAllowAction(for session: AgentSession) -> ApprovalAction {
        let updates = session.permissionRequest?.suggestedUpdates ?? []
        guard let rule = updates.first(where: { $0.isRuleAddition }) else {
            if session.jumpTarget?.terminalApp == "Paseo" {
                return .paseoAction(requestID: session.permissionRequest?.paseoContext?.requestID ?? "unavailable", actionID: "unsupported-standing-permission")
            }
            return .allowOnce
        }
        return .allowWithUpdates([rule])
    }

    /// Answers a permission request the user wrote a standing rule for.
    ///
    /// Silenced sessions are left alone. A rule that fires on something the
    /// island never showed is a decision made entirely out of sight, and the
    /// user cannot notice it went wrong.
    private func autoAnsweredPermission(for event: AgentEvent) -> Bool {
        guard case let .permissionRequested(payload) = event,
              let session = state.session(id: payload.sessionID),
              session.phase == .waitingForApproval,
              session.jumpTarget?.terminalApp != "Paseo",
              !settings.notificationFilters.isSilenced(session),
              let rule = settings.autoResponse.rule(for: session) else {
            return false
        }

        approvePermission(for: session.id, action: action(for: rule, in: session))
        lastActionMessage = lang.t("island.autoResponse.applied")
            .replacingOccurrences(of: "{pattern}", with: rule.pattern)
            .replacingOccurrences(of: "{behavior}", with: lang.t(rule.behavior.labelKey))
        return true
    }

    private func action(for rule: AutoResponseRule, in session: AgentSession) -> ApprovalAction {
        guard let mode = rule.behavior.permissionMode else { return .allowOnce }
        return modeAction(mode, for: session)
    }

    /// Falls back to a one-off approval for agents that do not read a mode
    /// change back, so the shortcut still answers the prompt rather than
    /// claiming a mode the agent will never enter.
    private func modeAction(_ mode: ClaudePermissionMode, for session: AgentSession) -> ApprovalAction {
        guard let update = session.permissionModeUpdate(for: mode) else {
            if session.jumpTarget?.terminalApp == "Paseo" {
                return .paseoAction(requestID: session.permissionRequest?.paseoContext?.requestID ?? "unavailable", actionID: "unsupported-mode")
            }
            return .allowOnce
        }
        return .allowWithUpdates([update])
    }

    var agentIconStyle: AgentIconStyle {
        get { AgentIconStyle(rawValue: settings.display.agentIconStyleRawValue) ?? .pixel }
        set { settings.display.agentIconStyleRawValue = newValue.rawValue }
    }

    var ambientBackdropPreference: AmbientBackdropPreference {
        get { AmbientBackdropPreference(rawValue: settings.display.ambientBackdropRawValue) ?? .gradient }
        set { settings.display.ambientBackdropRawValue = newValue.rawValue }
    }

    var shelfExpiresAfter: ShelfExpiryOption {
        get { ShelfExpiryOption(rawValue: settings.display.shelfExpiresAfterRawValue) ?? .never }
        set {
            settings.display.shelfExpiresAfterRawValue = newValue.rawValue
            // Switching from never to a TTL should not leave anything already
            // past it sitting there for up to an hour until the timer next
            // fires.
            shelf.pruneExpired()
        }
    }

    /// "Expires in 3h", or nil while the setting is off or the item is
    /// somehow already past due (the pruning timer just hasn't reached it yet).
    func shelfExpiryCaption(for item: ShelfItem, now: Date = .now) -> String? {
        guard let ttl = shelfExpiresAfter.ttl else { return nil }
        let remaining = ttl - now.timeIntervalSince(item.addedAt)
        guard remaining > 0 else { return nil }

        if remaining < 3600 {
            return lang.t("shelf.expiresIn.minutes", Int((remaining / 60).rounded(.up)))
        }
        if remaining < 86400 {
            return lang.t("shelf.expiresIn.hours", Int((remaining / 3600).rounded(.up)))
        }
        return lang.t("shelf.expiresIn.days", Int((remaining / 86400).rounded(.up)))
    }

    /// Sessions that were already running when hooks were last installed.
    ///
    /// Only live ones count. A session that has since finished cannot be
    /// restarted and telling the user to restart it would be noise.
    var sessionsPredatingHookInstall: [AgentSession] {
        guard let installedAt = hooks.intentStore.lastHookInstallDate else { return [] }
        return state.sessions.filter {
            $0.firstSeenAt < installedAt && $0.phase != .completed && $0.isVisibleInIsland
        }
    }

    /// Writes a diagnostics file and reveals it, so it can be attached to a
    /// bug report. Nothing leaves the machine on its own.
    func exportDiagnostics() {
        let report = DiagnosticsReport(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            installedAgents: installedAgentDisplayNames,
            sessions: state.sessions.map { session in
                DiagnosticsReport.SessionLine(
                    tool: session.tool.displayName,
                    phase: String(describing: session.phase),
                    terminalApp: session.jumpTarget?.terminalApp,
                    isVisible: session.isVisibleInIsland
                        && !settings.notificationFilters.isSilenced(session),
                    updatedSecondsAgo: Int(Date.now.timeIntervalSince(session.updatedAt))
                )
            },
            activeFilterCount: settings.notificationFilters.activeRules.count,
            quietScenes: activeQuietSceneNames,
            generatedAt: .now
        )

        do {
            let url = try report.write(to: FileManager.default.temporaryDirectory)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            lastActionMessage = lang.t("settings.general.diagnostics.written")
        } catch {
            lastActionMessage = error.localizedDescription
        }
    }

    /// Which of the quiet scenes is in effect right now, named plainly.
    private var activeQuietSceneNames: [String] {
        var names: [String] = []
        let snapshot = quietScenes.snapshot
        if let modes = snapshot.activeFocusModes, !modes.isEmpty {
            names.append("focus: \(modes.sorted().joined(separator: "+"))")
        }
        if snapshot.screenIsObscured.isActive { names.append("screen locked") }
        if snapshot.screenIsBeingShared.isActive { names.append("screen sharing app open") }
        return names
    }

    /// Adds a filter rule from the island's right-click menu.
    ///
    /// Deduplicated, because right-clicking the same folder twice should not
    /// leave two identical rules for the user to delete one by one.
    func hideSessions(matching rule: SilenceRule) {
        let filters = settings.notificationFilters
        let alreadyPresent = filters.customRules.contains {
            $0.field == rule.field && $0.match == rule.match
                && $0.pattern.caseInsensitiveCompare(rule.pattern) == .orderedSame
        }
        guard !alreadyPresent else { return }
        filters.customRules.append(rule)
        lastActionMessage = lang.t("island.session.hidden")
            .replacingOccurrences(of: "{pattern}", with: rule.pattern)
    }

    /// Adds an auto-response rule from the island's right-click menu.
    ///
    /// Deduplication lives in the settings group, so the menu and the settings
    /// pane cannot end up with different ideas of what counts as a duplicate.
    func autoAnswerSessions(matching rule: AutoResponseRule) {
        settings.autoResponse.addRule(rule)
        lastActionMessage = lang.t("island.session.autoApproved")
            .replacingOccurrences(of: "{pattern}", with: rule.pattern)
    }

    func removeCustomSound(named name: String) {
        do {
            try customSounds.removeSound(named: name)
            customSoundsRevision += 1
        } catch {
            lastActionMessage = error.localizedDescription
        }
    }

    func previewSound(named name: String) {
        NotificationSoundService.play(name, volume: settings.sound.volume)
    }

    /// Sweeps out sessions nobody is waiting on.
    ///
    /// Runs on a slow timer rather than on every event: the point is to clear
    /// rows that stopped changing, and nothing arrives to trigger that.
    private func startIdleSessionCleanup() {
        let timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pruneIdleSessions() }
        }
        timer.tolerance = 60
        idleCleanupTimerBox.timer = timer
    }

    /// Sweeps out shelf items whose time is up. Most days this finds nothing:
    /// the setting defaults to never, and the timer costs nothing to leave
    /// running against that case.
    private func startShelfExpiryPruning() {
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.shelf.pruneExpired() }
        }
        timer.tolerance = 60
        shelfExpiryTimerBox.timer = timer
    }

    @discardableResult
    func pruneIdleSessions(now: Date = .now) -> [String] {
        guard let interval = settings.behaviour.idleSessionCleanup.interval else { return [] }
        let removed = state.pruneIdleSessions(olderThan: interval, now: now)
        for id in removed {
            // A card left on screen for a session that no longer exists would
            // have no working buttons.
            dismissNotificationSurfaceIfPresent(for: id)
        }
        return removed
    }

    /// Tracks which usage windows have already been warned about.
    private var usageThresholdMonitor = UsageThresholdMonitor(threshold: 0)

    /// Raises one card per window that crosses the user's threshold.
    ///
    /// Deliberately not a repeating warning: a quota that stays over 80% for
    /// four hours would otherwise nag on every refresh.
    func checkUsageThreshold() {
        let threshold = settings.usage.alertThreshold
        guard threshold > 0 else {
            usageThresholdMonitor = UsageThresholdMonitor(threshold: 0)
            return
        }
        usageThresholdMonitor.threshold = threshold

        let crossed = usageThresholdMonitor.crossings(in: currentUsageWindows())
        guard let worst = crossed.max(by: { $0.usedPercentage < $1.usedPercentage }) else { return }

        NotificationSoundService.play(.usageAlmostFull, settings: settings.sound)
        lastActionMessage = lang.t("island.usage.thresholdReached")
            .replacingOccurrences(of: "{window}", with: worst.label)
            .replacingOccurrences(of: "{value}", with: "\(Int(worst.usedPercentage.rounded()))")
    }

    func currentUsageWindows() -> [UsageThresholdMonitor.Window] {
        var windows: [UsageThresholdMonitor.Window] = []
        if let claude = claudeUsageSnapshot {
            if let fiveHour = claude.fiveHour {
                windows.append(.init(id: "claude", label: "5h", usedPercentage: fiveHour.usedPercentage, resetsAt: fiveHour.resetsAt))
            }
            if let sevenDay = claude.sevenDay {
                windows.append(.init(id: "claude", label: "7d", usedPercentage: sevenDay.usedPercentage, resetsAt: sevenDay.resetsAt))
            }
        }
        if let codex = codexUsageSnapshot {
            windows.append(contentsOf: codex.windows.map {
                .init(id: "codex", label: $0.label, usedPercentage: $0.usedPercentage, resetsAt: $0.resetsAt)
            })
        }
        return windows
    }

    var islandSurfaceAwaitsUserAction: Bool {
        guard let sessionID = islandSurface.sessionID,
              !delegatedSessionIDs.contains(sessionID),
              let session = state.session(id: sessionID) else {
            return false
        }
        return session.phase.requiresAttention
    }

    private func scheduleNotificationSurfacePresentationIfNeeded(
        _ surface: IslandSurface,
        wasAlreadyCompleted: Bool,
        ingress: TrackedEventIngress
    ) {
        guard !wasAlreadyCompleted,
              notificationSurfaceIsEligibleForPresentation(surface, ingress: ingress),
              let sessionID = surface.sessionID,
              let session = state.session(id: sessionID) else {
            return
        }

        guard suppressFrontmostNotifications else {
            presentNotificationSurface(surface)
            return
        }

        notificationPresentationTask?.cancel()
        notificationPresentationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            let shouldSuppress = await self.isNotificationSessionAlreadyFrontmost(session)
            guard !Task.isCancelled,
                  !shouldSuppress,
                  self.notificationSurfaceIsEligibleForPresentation(surface, ingress: ingress) else {
                return
            }

            self.presentNotificationSurface(surface)
        }
    }

    private func notificationSurfaceIsEligibleForPresentation(
        _ surface: IslandSurface,
        ingress: TrackedEventIngress
    ) -> Bool {
        guard let sessionID = surface.sessionID,
              !delegatedSessionIDs.contains(sessionID),
              let session = state.session(id: sessionID) else {
            return false
        }

        return (ingress == .bridge || !isResolvingInitialLiveSessions)
            && (notchStatus == .closed || notchOpenReason == .notification)
            && !overlay.shouldPreserveCurrentNotificationSurface(against: surface)
            && surface.matchesCurrentState(of: session)
    }

    private func synchronizeSelection() {
        let delegatedIDs = delegatedSessionIDs
        let surfacedIDs = Set(surfacedSessions.map(\.id))

        if let activeAction = state.sessions.first(where: { $0.phase.requiresAttention && !delegatedIDs.contains($0.id) }) {
            selectedSessionID = activeAction.id
            return
        }

        guard let selectedSessionID,
              surfacedIDs.contains(selectedSessionID),
              state.session(id: selectedSessionID) != nil else {
            self.selectedSessionID = surfacedSessions.first?.id ?? state.sessions.first(where: { !delegatedIDs.contains($0.id) })?.id
            return
        }
    }

    /// Applies startup discovery results on the main thread after background I/O completes.
    private func applyStartupDiscoveryPayload(_ payload: SessionDiscoveryCoordinator.StartupDiscoveryPayload) {
        discovery.applyStartupDiscoveryPayload(payload)

        // Apply hooks binary URL and update the installed copy if the app ships a newer version.
        hooks.hooksBinaryURL = payload.hooksBinaryURL
        hooks.updateHooksBinaryIfNeeded()

        // Auto-install missing hooks and usage bridge, then run health checks.
        if payload.hooksBinaryURL != nil {
            Task { @MainActor [weak self] in
                guard let self else { return }

                // Wait for all status reads to complete before checking install state.
                await self.hooks.refreshAllHookStatusAndWait()

                // Reconcile persisted intent with what is actually on disk. For
                // legacy users this records existing hooks as `.installed` and
                // marks first-launch as complete so onboarding does not appear
                // on upgrade. Must run after status reads and before any
                // install decision.
                self.hooks.migrateIntentStoreIfNeeded()

                // Install only hooks the user has not explicitly opted out of.
                // `shouldAutoInstall` skips `.uninstalled` agents and agents
                // whose hooks are already present — it is the single checkpoint
                // that fixes #324.
                if self.hooks.shouldAutoInstall(.claudeCode) { self.installClaudeHooks() }
                if self.hooks.shouldAutoInstall(.codex) { self.installCodexHooks() }
                if self.hooks.shouldAutoInstall(.qoder) { self.installQoderHooks() }
                if self.hooks.shouldAutoInstall(.qwenCode) { self.installQwenCodeHooks() }
                if self.hooks.shouldAutoInstall(.factory) { self.installFactoryHooks() }
                if self.hooks.shouldAutoInstall(.codebuddy) { self.installCodebuddyHooks() }
                if self.hooks.shouldAutoInstall(.openCode) { self.installOpenCodePlugin() }
                if self.hooks.shouldAutoInstall(.cursor) { self.installCursorHooks() }
                if self.hooks.shouldAutoInstall(.gemini) { self.installGeminiHooks() }
                if self.hooks.shouldAutoInstall(.kimi) { self.installKimiHooks() }
                if self.hooks.shouldAutoInstall(.claudeUsageBridge) { self.installClaudeUsageBridge() }

                // Run health checks after install to detect stale paths, conflicts, etc.
                try? await Task.sleep(for: .milliseconds(500))
                await self.hooks.repairHooksIfNeeded()
            }
        }

        // Reconcile attachments and start monitoring (requires sessions to be loaded).
        monitoring.reconcileSessionAttachments()
        monitoring.startMonitoringIfNeeded()
    }


    private var sessionBuckets: (primary: [AgentSession], restored: [AgentSession], overflow: [AgentSession]) {
        if let cached = _cachedSessionBuckets {
            return cached
        }
        let result = computeSessionBuckets()
        _cachedSessionBuckets = result
        return result
    }

    private func computeSessionBuckets() -> (primary: [AgentSession], restored: [AgentSession], overflow: [AgentSession]) {
        let delegatedIDs = delegatedSessionIDs
        let now = Date.now
        // Silenced sessions drop out here rather than at the view, so they are
        // also absent from the counts, the notification surfaces and the sound.
        let isSilenced = settings.notificationFilters.silenceMatcher()
        let visibleSessions = state.sessions.filter { !isSilenced($0) && !delegatedIDs.contains($0.id) }
        let rankedSessions = visibleSessions.sorted { lhs, rhs in
            let lhsScore = displayPriority(for: lhs, now: now)
            let rhsScore = displayPriority(for: rhs, now: now)

            if lhsScore == rhsScore {
                if lhs.islandActivityDate == rhs.islandActivityDate {
                    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }

                return lhs.islandActivityDate > rhs.islandActivityDate
            }

            return lhsScore > rhsScore
        }

        var primary: [AgentSession] = []
        var restored: [AgentSession] = []
        var claimedLiveAttachmentKeys: Set<String> = []

        // `isVisibleInIsland` requires a live process or a live hook session.
        // After a relaunch nothing satisfies that until `ps`/`lsof` discovery
        // finishes, so the panel sat empty for 20-30s on a machine with many
        // agent processes. Registry rows that were active inside the stale
        // window go to `restored`: the list shows them right away as idle,
        // while the live counters keep counting only what is actually live.
        // Bounded independently of `completedStaleThreshold`: that setting says
        // how long a *completed* row keeps full presentation, and "Never" would
        // otherwise surface every row in the 24h registry — 45 sessions on a
        // busy day. Restored-but-unconfirmed rows are only interesting while
        // the work is still fresh.
        let restoreGrace = min(completedStaleThreshold.seconds, Self.restoredSessionVisibilityWindow)
        for session in rankedSessions {
            guard !session.isSubagentSession else { continue }
            if session.isCodexAppSession,
               session.isStaleCompletedForIsland(at: now, threshold: completedStaleThreshold.seconds) {
                continue
            }

            let isLive = session.isVisibleInIsland
            let isRecentlyActive = now.timeIntervalSince(session.islandActivityDate) < restoreGrace
            guard isLive || isRecentlyActive else { continue }

            if let liveAttachmentKey = monitoring.liveAttachmentKey(for: session) {
                guard claimedLiveAttachmentKeys.insert(liveAttachmentKey).inserted else {
                    continue
                }
            }

            if isLive {
                primary.append(session)
            } else {
                restored.append(session)
            }
        }

        let shownIDs = Set((primary + restored).map(\.id))
        let overflow = rankedSessions.filter { !shownIDs.contains($0.id) && !$0.isSubagentSession }
        return (primary, restored, overflow)
    }

    private func displayPriority(for session: AgentSession, now: Date) -> Int {
        var score = 0

        let presence = session.islandPresence(at: now)

        if session.isProcessAlive {
            score += presence == .inactive ? 3_000 : 12_000
        } else if session.isDemoSession || session.phase.requiresAttention {
            score += 6_000
        }

        if session.phase.requiresAttention {
            score += 10_000
        }

        if session.currentToolName?.isEmpty == false {
            score += 6_000
        }

        if session.jumpTarget != nil {
            score += 4_000
        }

        switch session.phase {
        case .running:
            score += 2_000
        case .waitingForApproval:
            score += 1_500
        case .waitingForAnswer:
            score += 1_200
        case .completed:
            score += 600
        }

        if session.isStaleCompletedForIsland(at: now, threshold: completedStaleThreshold.seconds) {
            score -= 900
        }

        let age = now.timeIntervalSince(session.islandActivityDate)
        switch age {
        case ..<120:
            score += 500
        case ..<900:
            score += 250
        case ..<3_600:
            score += 120
        case ..<21_600:
            score += 40
        default:
            break
        }

        return score
    }

    private func describe(_ event: AgentEvent) -> String {
        switch event {
        case let .sessionStarted(payload):
            return "Session started: \(payload.title)"
        case let .activityUpdated(payload):
            return payload.summary
        case let .permissionRequested(payload):
            return payload.request.summary
        case let .questionAsked(payload):
            return payload.prompt.title
        case let .sessionCompleted(payload):
            return payload.summary
        case let .jumpTargetUpdated(payload):
            return "Jump target updated to \(payload.jumpTarget.terminalApp)."
        case let .sessionMetadataUpdated(payload):
            if let currentTool = payload.codexMetadata.currentTool {
                return "Codex is running \(currentTool)."
            }

            return payload.codexMetadata.lastAssistantMessage ?? "Codex session metadata updated."
        case let .claudeSessionMetadataUpdated(payload):
            if let currentTool = payload.claudeMetadata.currentTool {
                return "Claude is running \(currentTool)."
            }

            return payload.claudeMetadata.lastAssistantMessage ?? "Claude session metadata updated."
        case let .geminiSessionMetadataUpdated(payload):
            return payload.geminiMetadata.lastAssistantMessage ?? "Gemini session metadata updated."
        case let .openCodeSessionMetadataUpdated(payload):
            if let currentTool = payload.openCodeMetadata.currentTool {
                return "OpenCode is running \(currentTool)."
            }

            return payload.openCodeMetadata.lastAssistantMessage ?? "OpenCode session metadata updated."
        case let .cursorSessionMetadataUpdated(payload):
            if let currentTool = payload.cursorMetadata.currentTool {
                return "Cursor is running \(currentTool)."
            }

            return payload.cursorMetadata.lastAssistantMessage ?? "Cursor session metadata updated."
        case let .actionableStateResolved(payload):
            return "Actionable state resolved for session \(payload.sessionID)."
        }
    }

    func quitApplication() {
        paseoQuestions.stop()
        NSApplication.shared.terminate(nil)
    }

}

// MARK: - Hex color helpers

extension String {
    var normalizedHexColorString: String {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard raw.count == 6, raw.allSatisfy(\.isHexDigit) else { return "#6E9FFF" }
        return "#\(raw.uppercased())"
    }
}

extension Color {
    init?(hex: String) {
        let raw = String(hex.normalizedHexColorString.dropFirst())
        guard let value = Int(raw, radix: 16) else { return nil }
        let red = Double((value >> 16) & 0xFF) / 255
        let green = Double((value >> 8) & 0xFF) / 255
        let blue = Double(value & 0xFF) / 255
        self = Color(red: red, green: green, blue: blue)
    }

    var opaqueHexString: String? {
        guard let nsColor = NSColor(self).usingColorSpace(.deviceRGB) else { return nil }
        let r = Int(round(nsColor.redComponent * 255))
        let g = Int(round(nsColor.greenComponent * 255))
        let b = Int(round(nsColor.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
