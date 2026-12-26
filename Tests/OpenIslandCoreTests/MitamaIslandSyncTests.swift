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

    @Test func openingTheIslandAlwaysRefreshesEvenJustAfterASuccess() {
        #expect(MitamaRefreshGate.shouldRefresh(.islandOpened, now: t0, lastSuccessAt: t0.addingTimeInterval(-30), inFlight: false))
        #expect(MitamaRefreshGate.shouldRefresh(.islandOpened, now: t0, lastSuccessAt: t0.addingTimeInterval(-4), inFlight: false))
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
        #expect(content.headline == nil)
    }

    @Test func anUrgentNoticeLeavesTheClosedBandHeadlineEmpty() throws {
        let urgent = MitamaNotification(id: 1, level: .urgent, title: "ディスク逼迫", body: "", createdAt: t0)
        let content = try #require(IslandPeekBand.content(for: [], mitamaAlerts: [urgent], now: t0))
        #expect(content.subject == .mitamaAlert)
        #expect(content.headline == nil)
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

    @Test(arguments: ["personal", "mitama", "gig", "shop"])
    func anAllowedDomainShowsTitleAndBody(domain: String) throws {
        let task = try decodeTask(#"{"id":"t","title":"決める件","body":"一行目","created_at":"2026-12-24T00:00:00Z","domain":"\#(domain)"}"#)
        #expect(!task.isCompany)
        #expect(task.islandHeadline == "決める件")
        #expect(task.islandDetail == "一行目")
    }

    @Test func aMitamaDomainDecisionIsNotTreatedAsCompanyContent() throws {
        let task = try decodeTask(#"{"id":"t","title":"承認して","body":"続き","created_at":"2026-12-24T00:00:00Z","domain":"mitama"}"#)
        #expect(!task.isCompany)
        #expect(task.islandHeadline == "承認して")
    }

    @Test(arguments: ["Gugenの請求", "ＭＡＫＡＳＥＴＡ案件", "具現化の件"])
    func companyMarkersInTitleHideContentEvenOnAPersonalDomain(title: String) throws {
        let task = try decodeTask(#"{"id":"t","title":"\#(title)","body":"個人用の一行","created_at":"2026-12-24T00:00:00Z","domain":"personal"}"#)
        #expect(task.isCompany)
        #expect(task.islandDetail == nil)
    }

    @Test func companyMarkersInBodyHideContentEvenOnAPersonalDomain() throws {
        let task = try decodeTask(#"{"id":"t","title":"無害な題","body":"makasetaの確認","created_at":"2026-12-24T00:00:00Z","domain":"personal"}"#)
        #expect(task.isCompany)
    }

    @Test(arguments: [
        #""title":"A社の見積を送る""#,
        #""title":"無害","recommended":"契約する""#,
        #""title":"無害","options":[{"key":"a","label":"進める","detail":"顧客へ連絡"},{"key":"b","label":"やめる"}]"#,
        #""title":"ま か・せ た の件""#,
        #""title":"G\u200bugen の件""#,
        #""title":"G\ufe0fugen の件""#,
        #""title":"会\udb40\udd00社の件""#,
        #""title":"請\u034f求の件""#,
        #""title":"く\u3099けん、g\u20ddugen""#,
    ])
    func wordsTheDatabaseTreatsAsCompanyAreHiddenOnAnAllowedDomain(fields: String) throws {
        let task = try decodeTask("{\"id\":\"t\",\"created_at\":\"2026-12-24T00:00:00Z\",\"domain\":\"mitama\",\(fields)}")
        #expect(task.isCompany)
        #expect(task.islandHeadline == "会社の件（中身はアプリで）")
        #expect(try #require(IslandPeekBand.requestContent(for: [task], now: t0)).headline == nil)
    }

    @Test func aCompanyWordInTheSourceIsNotShownAsTheSender() throws {
        let task = try decodeTask(#"{"id":"t","title":"無害","created_at":"2026-12-24T00:00:00Z","domain":"mitama","source":"gugen-sales-bot"}"#)
        #expect(task.isCompany)
        #expect(task.originLabel == "mitama")
        #expect(try #require(IslandPeekBand.requestContent(for: [task], now: t0)).agent == "mitama")
        let known = try decodeTask(#"{"id":"t","title":"請求の件","created_at":"2026-12-24T00:00:00Z","domain":"mitama","source":"grok-relay"}"#)
        #expect(known.originLabel == "Grok")
    }

    @Test(arguments: ["null", "[]", "{}", "7", #"["a",1,null,true]"#, #"[{"key":"a","label":"進める","n":1,"x":null}]"#])
    func anyShapeOfOptionsStillReadsTheRequest(options: String) throws {
        let task = try decodeTask("{\"id\":\"t\",\"title\":\"承認して\",\"created_at\":\"2026-12-24T00:00:00Z\",\"domain\":\"mitama\",\"options\":\(options)}")
        #expect(!task.isCompany)
        #expect(task.islandHeadline == "承認して")
    }

    @Test func theReadAsksForEverythingTheCompanyCheckNeeds() throws {
        let url = try #require(MitamaHumanTaskClient.openTasksURL(environment: MitamaEnvironment(url: URL(string: "https://example.invalid")!, apiKey: "k")))
        let select = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "select" }?.value)
        #expect(Set(["domain", "source", "recommended", "options", "resume_objective"]).isSubset(of: Set(select.split(separator: ",").map(String.init))))
    }

    @Test func companyMarkersInTheResumeObjectiveHideContentToo() throws {
        let task = try decodeTask(#"{"id":"t","title":"無害な題","body":"無害な本文","resume_objective":"Gugen の請求を直す","created_at":"2026-12-24T00:00:00Z","domain":"mitama"}"#)
        #expect(task.isCompany)
        #expect(task.islandObjective == nil)
    }

    @Test func homeworkSourceDoesNotStealTheBandHeadlineFromANewerRequest() throws {
        let oldHomework = try decodeTask(
            #"{"id":"h","title":"古い宿題","created_at":"2026-12-20T00:00:00Z","source":"homework","domain":"personal"}"#
        )
        let newer = try decodeTask(
            #"{"id":"n","title":"今日決める","created_at":"2026-12-24T00:00:00Z","source":"grok-relay","domain":"personal"}"#
        )
        let content = try #require(IslandPeekBand.requestContent(for: [oldHomework, newer], now: t0))
        #expect(content.headline == "今日決める")
        #expect(content.othersWaiting == 1)
    }

    @Test func onlyHomeworkRequestsLeaveTheBandHeadlineEmptyButKeepTheCount() throws {
        let a = try decodeTask(
            #"{"id":"h1","title":"宿題1","created_at":"2026-12-20T00:00:00Z","source":"homework","domain":"personal"}"#
        )
        let b = try decodeTask(
            #"{"id":"h2","title":"宿題2","created_at":"2026-12-21T00:00:00Z","source":"homework","domain":"personal"}"#
        )
        let content = try #require(IslandPeekBand.requestContent(for: [a, b], now: t0))
        #expect(content.headline == nil)
        #expect(content.othersWaiting == 1)
    }
}
