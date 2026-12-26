import Foundation
import Testing
import OpenIslandCore
@testable import OpenIslandApp

@MainActor
struct MitamaFeedCoordinatorMarkReadTests {
    private let environment = MitamaEnvironment(url: URL(string: "https://example.supabase.co")!, apiKey: "test-key")
    private let epoch = Date(timeIntervalSince1970: 1_000_000)

    private let rowJSON = #"[{"id":42,"level":"urgent","title":"題","body":"","created_at":"2026-12-24T00:00:00Z"}]"#

    private func session(failPatch: Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutingProtocol.self]
        RoutingProtocol.failPatch = failPatch
        RoutingProtocol.notificationsBody = Data(rowJSON.utf8)
        return URLSession(configuration: config)
    }

    private func coordinator(failPatch: Bool) -> MitamaFeedCoordinator {
        let coordinator = MitamaFeedCoordinator()
        let client = MitamaNotificationClient(environment: environment, session: session(failPatch: failPatch))
        coordinator.installForTesting(client: client, humanTaskClient: nil)
        return coordinator
    }

    @Test func whenMarkReadFailsAfterAPollRestoredTheRowItIsNotInsertedTwice() async throws {
        let coordinator = coordinator(failPatch: true)
        await coordinator.refresh()
        #expect(coordinator.notifications.count == 1)

        coordinator.markRead(coordinator.notifications[0])
        #expect(coordinator.notifications.isEmpty)

        await coordinator.refresh()
        #expect(coordinator.notifications.count == 1)

        try await Task.sleep(for: .seconds(4.5))
        #expect(coordinator.notifications.count == 1)
        #expect(coordinator.notifications[0].id == 42)
        #expect(coordinator.notificationMessage != nil)
    }

    @Test func whenMarkReadFailsAfterStopTheRowDoesNotComeBack() async throws {
        let coordinator = coordinator(failPatch: true)
        await coordinator.refresh()
        let row = try #require(coordinator.notifications.first)

        coordinator.markRead(row)
        coordinator.stop()

        try await Task.sleep(for: .seconds(4.5))
        #expect(coordinator.notifications.isEmpty)
    }
}

private final class RoutingProtocol: URLProtocol {
    nonisolated(unsafe) static var failPatch = false
    nonisolated(unsafe) static var notificationsBody = Data("[]".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let status: Int
        let body: Data
        if method == "PATCH" {
            status = Self.failPatch ? 500 : 204
            body = Data()
        } else {
            status = 200
            body = Self.notificationsBody
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}