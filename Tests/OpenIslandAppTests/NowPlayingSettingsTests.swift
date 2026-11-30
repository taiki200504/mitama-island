import Foundation
import Testing
@testable import OpenIslandApp

@MainActor
struct NowPlayingSettingsTests {
    private func makeSettings() -> NowPlayingSettings {
        let name = "now-playing-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name)!
        suite.removePersistentDomain(forName: name)
        return NowPlayingSettings(store: PreferenceStore(suite: suite))
    }

    @Test("The adapter is opt-in and display options default on")
    func defaults() {
        let settings = makeSettings()

        #expect(!settings.enabled)
        #expect(settings.showsInClosedIsland)
        #expect(settings.sneakPeekOnTrackChange)
    }

    @Test("Every switch persists independently")
    func persistsIndependently() {
        let settings = makeSettings()

        settings.enabled = true
        settings.showsInClosedIsland = false
        settings.sneakPeekOnTrackChange = false

        #expect(settings.enabled)
        #expect(settings.showsInClosedIsland == false)
        #expect(settings.sneakPeekOnTrackChange == false)
    }
}
