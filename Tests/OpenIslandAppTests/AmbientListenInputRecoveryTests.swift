import Foundation
import Testing
@testable import OpenIslandApp

/// The retry rule for a stalled microphone: one attempt is not enough, but
/// retrying too often would thrash the audio engine.
@Suite struct AmbientListenInputRecoveryTests {
    private let now = Date(timeIntervalSince1970: 1_000)

    @Test("A stall shorter than 60 seconds after a failed restart waits")
    func waitsBeforeRetry() {
        #expect(!AmbientListenSession.shouldAttemptInputRecovery(
            now: now, lastRestartAt: now.addingTimeInterval(-10), recoveryAttempted: true
        ))
        #expect(!AmbientListenSession.shouldAttemptInputRecovery(
            now: now, lastRestartAt: now.addingTimeInterval(-59.9), recoveryAttempted: true
        ))
    }

    @Test("A stall of 60 seconds or more is retried")
    func retriesAfterCooldown() {
        #expect(AmbientListenSession.shouldAttemptInputRecovery(
            now: now, lastRestartAt: now.addingTimeInterval(-60), recoveryAttempted: true
        ))
        #expect(AmbientListenSession.shouldAttemptInputRecovery(
            now: now, lastRestartAt: now.addingTimeInterval(-61), recoveryAttempted: true
        ))
    }

    @Test("After input recovers the count starts over, so the next stall tries at once")
    func recountsAfterRecovery() {
        #expect(AmbientListenSession.shouldAttemptInputRecovery(
            now: now, lastRestartAt: now.addingTimeInterval(-1), recoveryAttempted: false
        ))
    }
}
