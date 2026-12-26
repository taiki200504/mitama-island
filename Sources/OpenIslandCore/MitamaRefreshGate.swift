import Foundation

/// Why the island wants mitama's queue read again.
public enum MitamaRefreshTrigger: Equatable, Sendable {
    /// The owner opened the island (click, hover, shortcut).
    case islandOpened
    /// The island app came to the front.
    case appActivated
    /// The Mac woke from sleep.
    case wake
    /// The network came back after being down.
    case networkBack
    /// The background loop. Never held back by the gate; the loop's own
    /// cadence is the throttle here.
    case loop
}

/// Decides whether an on-demand read should start now.
///
/// Opening the island, waking, and reactivating all tend to fire in a burst
/// (hover, then click, then focus). Each one that goes to the network is a
/// request the battery pays for, so a read that succeeded in the last few
/// seconds is treated as fresh and the burst collapses to one read.
public enum MitamaRefreshGate {
    /// A successful read within this window is fresh enough for any
    /// on-demand trigger.
    public static let coalesceWindow: TimeInterval = 10

    public static func shouldRefresh(
        _ trigger: MitamaRefreshTrigger,
        now: Date,
        lastSuccessAt: Date?,
        inFlight: Bool
    ) -> Bool {
        if inFlight { return false }
        if trigger == .loop { return true }
        if trigger == .islandOpened { return true }
        guard let lastSuccessAt else { return true }
        return now.timeIntervalSince(lastSuccessAt) >= coalesceWindow
    }
}
