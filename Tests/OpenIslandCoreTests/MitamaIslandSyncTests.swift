import Foundation
import Testing
@testable import OpenIslandCore

/// 島と mitama の反映ずれ（取り直すきっかけ・既読の範囲・依頼の見せ方）の試験。
struct MitamaIslandSyncTests {
    private let environment = MitamaEnvironment(url: URL(string: "https://example.supabase.co")!, apiKey: "test-key")
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func decodeTask(_ json: String) throws -> MitamaHumanTask {
        try MitamaNotificationClient(environment: environment).decoder.decode(MitamaHumanTask.self, from: Data(json.utf8))
    }

    private func queryItems(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            result[item.name] = item.value ?? ""
        }
        return result
    }

    // MARK: - 取り直すきっかけ

    @Test func openingTheIslandRefreshesUnlessTheLastReadWasTenSecondsAgo() {
        #expect(MitamaRefreshGate.shouldRefresh(.islandOpened, now: t0, lastSuccessAt: t0.addingTimeInterval(-30), inFlight: false))
        #expect(!MitamaRefreshGate.shouldRefresh(.islandOpened, now: t0, lastSuccessAt: t0.addingTimeInterval(-4), inFlight: false))
    }

    @Test func aRefreshNeverStartsWhileOneIsInFlight() {
        #expect(!MitamaRefreshGate.shouldRefresh(.wake, now: t0, lastSuccessAt: nil, inFlight: true))
        #expect(!MitamaRefreshGate.shouldRefresh(.loop, now: t0, lastSuccessAt: nil, inFlight: true))
    }

    @Test func wakeActivationAndNetworkReturnAlsoCoalesce() {
        for trigger in [MitamaRefreshTrigger.wake, .appActivated, .networkBack] {
            #expect(MitamaRefreshGate.shouldRefresh(trigger, now: t0, lastSuccessAt: nil, inFlight: false))
            #expect(!MitamaRefreshGate.shouldRefresh(trigger, now: t0, lastSuccessAt: t0.addingTimeInterval(-2), inFlight: false))
        }
    }

    @Test func theLoopIsNeverHeldBackByTheTenSecondGate() {
        #expect(MitamaRefreshGate.shouldRefresh(.loop, now: t0, lastSuccessAt: t0.addingTimeInterval(-1), inFlight: false))
    }

    // MARK: - 読み取りの範囲

    @Test func theUnreadQueueAlsoHidesTheIslandsOwnWaitingNotices() throws {
        let url = try #require(MitamaNotificationClient.actionableURL(environment: environment, limit: 20))
        let items = queryItems(url)
        // `island:*` だけだと `island-waiting:<id>`（遠隔返答の催促）が島へ戻ってくる。
        #expect(items["or"] == "(source_ref.is.null,source_ref.not.like.island*)")
        #expect(items["read"] == "eq.false")
    }

    @Test func openRequestsAreReadFromEverySourceNotOnlyTheRelays() throws {
        let url = try #require(MitamaHumanTaskClient.openTasksURL(environment: environment))
        let items = queryItems(url)
        #expect(items["source"] == nil)
        #expect(items["status"] == "eq.open")
        #expect(items["select"]?.contains("domain") == true)
    }

    // MARK: - 依頼の見せ方（会社の件は島に出さない）

    @Test func aCompanyRequestShowsOnlyAPlaceholderOnTheIsland() throws {
        let task = try decodeTask(#"{"id":"t","title":"請求書の送付先","body":"顧客名と金額","created_at":"2026-12-24T00:00:00Z","source":"grok-relay","domain":"business"}"#)
        #expect(task.islandHeadline == "会社の件（中身はアプリで）")
        #expect(task.islandDetail == nil)
    }

    @Test func aPersonalRequestShowsItsTitleAndFirstLineOfBody() throws {
        let task = try decodeTask(#"{"id":"t","title":"旅程を決める","body":"一行目\n二行目","created_at":"2026-12-24T00:00:00Z","source":"dots-relay","domain":"personal"}"#)
        #expect(task.islandHeadline == "旅程を決める")
        #expect(task.islandDetail == "一行目")
        #expect(task.originLabel == "Dots")
    }

    @Test func theSenderNameComesFromTheRealSourceNotAFixedGrok() throws {
        let codex = try decodeTask(#"{"id":"a","title":"x","created_at":"2026-12-24T00:00:00Z","source":"codex-relay"}"#)
        let none = try decodeTask(#"{"id":"b","title":"x","created_at":"2026-12-24T00:00:00Z"}"#)
        #expect(codex.originLabel == "Codex")
        #expect(none.originLabel == "mitama")
    }

    @Test func approvalRequestsAreLabelledAsApprovalsNotDecisions() throws {
        let approval = try decodeTask(#"{"id":"a","title":"x","created_at":"2026-12-24T00:00:00Z","source":"approval-relay"}"#)
        let decision = try decodeTask(#"{"id":"b","title":"x","created_at":"2026-12-24T00:00:00Z","source":"grok-relay"}"#)
        #expect(approval.islandKind == .approval)
        #expect(decision.islandKind == .decision)
    }

    // MARK: - 閉じた帯の見出し

    @Test func aRequestNamesItsSenderAndAskInTheBandInsteadOfAnAlertToken() throws {
        let task = try decodeTask(#"{"id":"t","title":"旅程を決める","created_at":"2026-12-24T00:00:00Z","source":"grok-relay","domain":"personal"}"#)
        let content = try #require(IslandPeekBand.requestContent(for: [task], now: t0))
        #expect(content.agent == "Grok")
        #expect(content.subject == .mitamaRequest(isApproval: false))
        #expect(content.headline == "旅程を決める")
    }

    @Test func aCompanyRequestInTheBandCarriesNoTitle() throws {
        let task = try decodeTask(#"{"id":"t","title":"請求書の送付先","created_at":"2026-12-24T00:00:00Z","source":"grok-relay","domain":"business"}"#)
        let content = try #require(IslandPeekBand.requestContent(for: [task], now: t0))
        #expect(content.headline == "会社の件（中身はアプリで）")
    }

    @Test func aPersonalNoticeCarriesItsTitleAsTheHeadline() throws {
        let urgent = MitamaNotification(id: 1, level: .urgent, title: "ディスク逼迫", body: "", createdAt: t0, domain: "personal")
        let content = try #require(IslandPeekBand.content(for: [], mitamaAlerts: [urgent], now: t0))
        #expect(content.subject == .mitamaAlert)
        #expect(content.headline == "ディスク逼迫")
    }

    // MARK: - 区分が会社・不明のとき中身を出さない

    @Test(arguments: [#","domain":"business""#, #","domain":"unknown-x""#, #","domain":"""#, ""])
    func aCompanyOrUnknownDomainNeverExposesTitleBodyOrObjective(domainJSON: String) throws {
        let json = #"{"id":"t","title":"架空の題","body":"架空の本文","resume_objective":"架空の実行内容","created_at":"2026-12-24T00:00:00Z","source":"grok-relay"\#(domainJSON)}"#
        let task = try decodeTask(json)
        #expect(task.isCompany)
        #expect(task.islandHeadline == "会社の件（中身はアプリで）")
        #expect(task.islandDetail == nil)
        #expect(task.islandBody == "会社の件です。中身は Hub で確認してください。")
        #expect(task.islandObjective == nil)
    }

    @Test func aPersonalDomainIsTheOnlyOneThatShowsContent() throws {
        let task = try decodeTask(#"{"id":"t","title":"架空の題","body":"架空の本文","resume_objective":"架空の実行内容","created_at":"2026-12-24T00:00:00Z","domain":" Personal "}"#)
        #expect(!task.isCompany)
        #expect(task.islandBody == "架空の本文")
        #expect(task.islandObjective == "架空の実行内容")
    }

    @Test(arguments: [nil, "business", "unknown-x"] as [String?])
    func aCompanyOrUnknownNoticeCarriesNoHeadlineInTheClosedBand(domain: String?) throws {
        let urgent = MitamaNotification(id: 1, level: .urgent, title: "架空の題", body: "", createdAt: t0, domain: domain)
        let content = try #require(IslandPeekBand.content(for: [], mitamaAlerts: [urgent], now: t0))
        #expect(content.headline == nil)
    }
}
