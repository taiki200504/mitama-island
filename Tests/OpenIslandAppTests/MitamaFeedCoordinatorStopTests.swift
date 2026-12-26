import Foundation
import Testing
import OpenIslandCore
@testable import OpenIslandApp

/// 呼ばれたら止まり、`release()` で先に進む。
private actor RefreshWaitGate {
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

@MainActor
struct MitamaFeedCoordinatorStopTests {
    private let environment = MitamaEnvironment(url: URL(string: "https://example.supabase.co")!, apiKey: "test-key")

    @Test func aRefreshFinishingAfterStopLeavesTheStateEmpty() async throws {
        let gate = RefreshWaitGate()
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

    @Test func openingTheIslandWhileARefreshIsInFlightWaitsForOneFollowUpRead() async throws {
        let gate = RefreshWaitGate()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CountingNotificationProtocol.self]
        CountingNotificationProtocol.fetchCount = 0
        let session = URLSession(configuration: config)
        let client = MitamaNotificationClient(environment: environment, session: session)
        let humanClient = MitamaHumanTaskClient(environment: environment, transport: { request in
            await gate.wait()
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let coordinator = MitamaFeedCoordinator()
        coordinator.installForTesting(client: client, humanTaskClient: humanClient)

        let loopTask = Task { await coordinator.refresh(trigger: .loop) }
        await Task.yield()

        coordinator.refreshIfStale(.islandOpened)
        coordinator.refreshIfStale(.islandOpened)

        await gate.release()
        await loopTask.value
        var fetches = 0
        for _ in 0..<50 where fetches < 2 {
            try await Task.sleep(for: .milliseconds(100))
            fetches = CountingNotificationProtocol.fetchCount
        }
        #expect(fetches == 2)
    }
}

private final class CountingNotificationProtocol: URLProtocol {
    nonisolated(unsafe) static var fetchCount = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Data(#"[{"id":1,"level":"urgent","title":"t","body":"","created_at":"2026-12-24T00:00:00Z"}]"#.utf8)
        if request.httpMethod == "GET" {
            Self.fetchCount += 1
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
