import Foundation

/// The state shared by the running Mac app with the expanded Island.
public struct MitamaCompanionState: Decodable, Equatable, Sendable {
    public let pid: Int32
    public let hasDecision: Bool
    public let isRecording: Bool
    private let canStop: Bool
    private let stopSocket: String?

    public var recordingStopSocket: String? {
        guard isRecording, canStop, let stopSocket,
              stopSocket.utf8.count == 18, stopSocket.hasPrefix("s-"),
              stopSocket.dropFirst(2).allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return stopSocket
    }

    public var canStopRecording: Bool { recordingStopSocket != nil }

    public static func read(from url: URL) -> (state: Self, modifiedAt: Date)? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 1024,
              let modifiedAt = values.contentModificationDate,
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(Self.self, from: data),
              state.pid > 0 else { return nil }
        return (state, modifiedAt)
    }

    public static func matchesRunningApp(bundleID: String?, launchedAt: Date?, modifiedAt: Date) -> Bool {
        guard bundleID == MitamaAppLink.bundleIdentifier, let launchedAt else { return false }
        return modifiedAt >= launchedAt
    }
}
