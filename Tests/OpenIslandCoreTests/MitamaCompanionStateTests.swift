import Foundation
import Testing
@testable import OpenIslandCore

struct MitamaCompanionStateTests {
    @Test func readsCompanionSnapshot() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(MitamaCompanionState.read(from: file) == nil)

        let json = #"{"pid":150,"hasDecision":true,"isRecording":true,"canStop":false}"#
        try Data(json.utf8).write(to: file, options: .atomic)
        let snapshot = try #require(MitamaCompanionState.read(from: file)).state
        #expect(snapshot.pid == 150)
        #expect(snapshot.hasDecision)
        #expect(snapshot.isRecording)
        #expect(!snapshot.canStopRecording)
    }

    @Test func doesNotOfferStopWhenAnIdleSnapshotSaysItCanStop() throws {
        let json = #"{"pid":150,"hasDecision":false,"isRecording":false,"canStop":true}"#
        let snapshot = try JSONDecoder().decode(MitamaCompanionState.self, from: Data(json.utf8))
        #expect(!snapshot.canStopRecording)
    }

    @Test func requiresASocketFromTheRenderedRecording() throws {
        let valid = #"{"pid":150,"hasDecision":true,"isRecording":true,"canStop":true,"stopSocket":"s-0123456789abcdef"}"#
        let state = try JSONDecoder().decode(MitamaCompanionState.self, from: Data(valid.utf8))
        #expect(state.canStopRecording)
        #expect(state.recordingStopSocket == "s-0123456789abcdef")

        for name in ["../stop", "s-0123456789abcde/", ""] {
            let invalid = valid.replacingOccurrences(of: "s-0123456789abcdef", with: name)
            let snapshot = try JSONDecoder().decode(MitamaCompanionState.self, from: Data(invalid.utf8))
            #expect(!snapshot.canStopRecording)
        }
    }

    @Test func rejectsStateFromPreviousProcessOrDifferentBundle() {
        let launch = Date(timeIntervalSince1970: 100)
        let update = launch.addingTimeInterval(1)
        #expect(MitamaCompanionState.matchesRunningApp(bundleID: MitamaAppLink.bundleIdentifier,
            launchedAt: launch, modifiedAt: update))
        #expect(!MitamaCompanionState.matchesRunningApp(bundleID: MitamaAppLink.bundleIdentifier,
            launchedAt: update, modifiedAt: launch))
        #expect(!MitamaCompanionState.matchesRunningApp(bundleID: "other.app",
            launchedAt: launch, modifiedAt: update))
        #expect(!MitamaCompanionState.matchesRunningApp(bundleID: MitamaAppLink.bundleIdentifier,
            launchedAt: nil, modifiedAt: update))
    }
}
