import Foundation
import Testing
import OpenIslandCore
@testable import OpenIslandApp

@MainActor
struct MitamaFeedCoordinatorStopTests {
    private let environment = MitamaEnvironment(url: URL(string: "https://example.supabase.co")!, apiKey: "test-key")

    /// 呼ばれたら止まり、`release()` で架空の1件を返す転送。
    actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    @Test func aRefreshFinishingAfterStopLeavesTheStateEmpty() async throws {
        let gate = Gate()
        let body = Data(#"[{"id":"t","title":"架空の題","body":"架空の本文","created_at":"2026-12-24T00:00:00Z","domain":"personal"}]"#.utf8)
        let humanClient = MitamaHumanTaskClient(environment: environment, transport: { request in
            await gate.wait()
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let coordinator = MitamaFeedCoordinator()
        coordinator.installForTesting(client: MitamaNotificationClient(environment: environment), humanTaskClient: humanClient)

        coordinator.refreshIfStale(.islandOpened)
        let task = try #require(coordinator.refreshTask)
        await Task.yield()
        coordinator.stop()
        await gate.release()
        await task.value

        #expect(coordinator.humanTasks.isEmpty)
        #expect(coordinator.notifications.isEmpty)
        #expect(coordinator.humanTaskMessage == nil)
        #expect(coordinator.client == nil)
        #expect(!coordinator.isRunning)
    }
}
