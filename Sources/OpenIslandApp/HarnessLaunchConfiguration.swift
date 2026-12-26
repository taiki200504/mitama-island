import Foundation

struct HarnessLaunchConfiguration {
    let scenario: IslandDebugScenario?
    let presentOverlay: Bool
    let shouldStartBridge: Bool
    let shouldPerformBootAnimation: Bool
    let captureDelay: TimeInterval?
    let autoExitAfter: TimeInterval?
    let artifactDirectoryURL: URL?
    /// Raw value of the settings tab to display before capturing.
    let settingsTab: String?
    let interactiveOverlay: Bool

    var isNoninteractiveSnapshot: Bool {
        scenario != nil && !interactiveOverlay && !shouldStartBridge && settingsTab == nil
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        interactiveOverlay = Self.boolValue(environment["OPEN_ISLAND_HARNESS_INTERACTIVE_OVERLAY"], default: false)
        scenario = Self.scenarioValue(from: environment["OPEN_ISLAND_HARNESS_SCENARIO"])
        presentOverlay = Self.boolValue(
            environment["OPEN_ISLAND_HARNESS_PRESENT_OVERLAY"],
            default: false
        )
        shouldStartBridge = Self.boolValue(
            environment["OPEN_ISLAND_HARNESS_START_BRIDGE"],
            default: true
        )
        // 起動のたびに島を開いて挨拶しない（2026-12-27 本人）。見た目の確認の時だけ環境変数で出す。
        shouldPerformBootAnimation = Self.boolValue(
            environment["OPEN_ISLAND_HARNESS_BOOT_ANIMATION"],
            default: false
        )
        captureDelay = Self.timeIntervalValue(
            from: environment["OPEN_ISLAND_HARNESS_CAPTURE_DELAY_SECONDS"]
        )
        autoExitAfter = Self.timeIntervalValue(
            from: environment["OPEN_ISLAND_HARNESS_AUTO_EXIT_SECONDS"]
        )
        artifactDirectoryURL = Self.directoryURLValue(
            from: environment["OPEN_ISLAND_HARNESS_ARTIFACT_DIR"]
        )
        settingsTab = environment["OPEN_ISLAND_HARNESS_SETTINGS_TAB"]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func scenarioValue(from rawValue: String?) -> IslandDebugScenario? {
        guard let rawValue else {
            return nil
        }

        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return nil
        }

        return IslandDebugScenario.allCases.first { scenario in
            scenario.rawValue.caseInsensitiveCompare(normalized) == .orderedSame
        }
    }

    private static func boolValue(_ rawValue: String?, default defaultValue: Bool) -> Bool {
        guard let rawValue else {
            return defaultValue
        }

        let normalized = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else {
            return defaultValue
        }

        return switch normalized {
        case "1", "true", "yes", "on":
            true
        case "0", "false", "no", "off":
            false
        default:
            defaultValue
        }
    }

    private static func timeIntervalValue(from rawValue: String?) -> TimeInterval? {
        guard let rawValue else {
            return nil
        }

        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = TimeInterval(normalized),
              seconds > 0 else {
            return nil
        }

        return seconds
    }

    private static func directoryURLValue(from rawValue: String?) -> URL? {
        guard let rawValue else {
            return nil
        }

        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return nil
        }

        return URL(fileURLWithPath: normalized, isDirectory: true)
    }
}
