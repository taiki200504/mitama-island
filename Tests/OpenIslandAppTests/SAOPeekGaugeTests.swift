import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
@Suite("SAO peek gauge")
struct SAOPeekGaugeTests {
    @Test("justNow is full and lime")
    func justNow() {
        let level = SAOPeekGauge.level(elapsed: .justNow)
        #expect(level.fraction == 1.0)
        #expect(level.tint == SAOGrammar.Palette.hpLimeEnd)
    }

    @Test("9 minutes is still lime, just under the fraction from the raw formula")
    func nineMinutes() {
        let level = SAOPeekGauge.level(elapsed: .minutes(9))
        #expect(abs(level.fraction - 0.7) < 0.0001)
        #expect(level.tint == SAOGrammar.Palette.hpLimeEnd)
    }

    @Test("10 minutes turns the gauge orange, at the boundary the formula names")
    func tenMinutes() {
        let level = SAOPeekGauge.level(elapsed: .minutes(10))
        #expect(abs(level.fraction - (1 - 10.0 / 30.0)) < 0.0001)
        #expect(level.tint == SAOGrammar.Palette.accentOrange)
    }

    @Test("30 minutes floors the fraction at 0.2 rather than letting it hit zero")
    func thirtyMinutes() {
        let level = SAOPeekGauge.level(elapsed: .minutes(30))
        #expect(level.fraction == 0.2)
        #expect(level.tint == SAOGrammar.Palette.accentOrange)
    }

    @Test("An hour or more is a thin red sliver")
    func oneHour() {
        let level = SAOPeekGauge.level(elapsed: .hours(1))
        #expect(level.fraction == 0.15)
        #expect(level.tint == SAOGrammar.Palette.danger)
    }

    @Test("Upcoming fills toward full as the start time approaches")
    func upcomingFillsIn() {
        #expect(abs(SAOPeekGauge.levelForUpcoming(minutesUntil: 60).fraction - 0.0) < 0.0001)
        #expect(abs(SAOPeekGauge.levelForUpcoming(minutesUntil: 30).fraction - 0.5) < 0.0001)
        #expect(SAOPeekGauge.levelForUpcoming(minutesUntil: 0).fraction == 1.0)
    }

    @Test("Upcoming caps at an hour out — further away reads the same as an hour")
    func upcomingCapsAtAnHour() {
        let farAway = SAOPeekGauge.levelForUpcoming(minutesUntil: 480)
        let anHourOut = SAOPeekGauge.levelForUpcoming(minutesUntil: 60)
        #expect(farAway.fraction == anHourOut.fraction)
    }

    @Test("Urgent is always full and red")
    func urgentConstant() {
        #expect(SAOPeekGauge.urgent.fraction == 1.0)
        #expect(SAOPeekGauge.urgent.tint == SAOGrammar.Palette.danger)
    }

    private func peekContent(elapsed: IslandPeekBand.Elapsed, others: Int = 0) -> IslandPeekBand.Content {
        IslandPeekBand.Content(agent: "CODEX", subject: .session(.waitingForApproval), elapsed: elapsed, othersWaiting: others)
    }

    @Test("A waiting body's gauge matches level(elapsed:)")
    func waitingBodyUsesElapsedLevel() {
        let body = IslandClosedBody.waiting(peekContent(elapsed: .minutes(5)))
        let level = SAOPeekGauge.gaugeLevel(for: body)
        #expect(level.fraction == SAOPeekGauge.level(elapsed: .minutes(5)).fraction)
        #expect(!SAOPeekGauge.isUrgent(body))
        #expect(SAOPeekGauge.tailIsWaiting(for: body))
    }

    @Test("An urgent body's gauge is the fixed urgent level and is marked urgent")
    func urgentBodyUsesUrgentLevel() {
        let body = IslandClosedBody.urgent(peekContent(elapsed: .justNow))
        let level = SAOPeekGauge.gaugeLevel(for: body)
        #expect(level.fraction == SAOPeekGauge.urgent.fraction)
        #expect(level.tint == SAOPeekGauge.urgent.tint)
        #expect(SAOPeekGauge.isUrgent(body))
    }

    @Test("A next-event body's gauge matches levelForUpcoming and is never marked waiting")
    func nextEventBodyUsesUpcomingLevel() {
        let band = UpcomingCalendarEvent.Band(title: "Standup", startsAt: .now, minutesUntil: 20, othersAhead: 1)
        let body = IslandClosedBody.nextEvent(band)
        let level = SAOPeekGauge.gaugeLevel(for: body)
        #expect(abs(level.fraction - SAOPeekGauge.levelForUpcoming(minutesUntil: 20).fraction) < 0.0001)
        #expect(SAOPeekGauge.othersCount(for: body) == 1)
        #expect(!SAOPeekGauge.tailIsWaiting(for: body))
    }

    @Test("Elapsed text has no seconds and no localization")
    func elapsedTextTokens() {
        #expect(SAOPeekGauge.text(for: .justNow) == "NOW")
        #expect(SAOPeekGauge.text(for: .minutes(7)) == "7M")
        #expect(SAOPeekGauge.text(for: .hours(3)) == "3H")
    }

    @Test("An event-started body reads NOW with the start–end range, and carries the title")
    func eventStartedReadsNowWithTheTimeRange() {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 00:00:00 UTC
        let body = IslandClosedBody.eventStarted(
            title: "Design sync",
            startedAt: startedAt,
            endsAt: startedAt.addingTimeInterval(1_800),
            url: nil
        )
        #expect(SAOPeekGauge.label(for: body) == "NOW")
        #expect(SAOPeekGauge.elapsedText(for: body).contains("–"))
        #expect(SAOPeekGauge.eventTitle(for: body) == "Design sync")
        #expect(SAOPeekGauge.othersCount(for: body) == 0)
        #expect(!SAOPeekGauge.tailIsWaiting(for: body))
    }

    @Test("Event-started bodies carry eventTitle; waiting bodies carry sessionTitle")
    func peekTitlesSplitByBodyKind() {
        let waiting = IslandClosedBody.waiting(peekContent(elapsed: .minutes(1)))
        #expect(SAOPeekGauge.eventTitle(for: waiting) == nil)
        #expect(SAOPeekGauge.sessionTitle(for: waiting) == nil)

        let titledPeek = IslandPeekBand.Content(
            agent: "CODEX",
            subject: .session(.waitingForApproval),
            elapsed: .minutes(8),
            othersWaiting: 0,
            sessionTitle: "Codex · open-island"
        )
        let titledWait = IslandClosedBody.waiting(titledPeek)
        #expect(SAOPeekGauge.sessionTitle(for: titledWait) == "Codex · open-island")
        #expect(SAOPeekGauge.eventTitle(for: titledWait) == nil)

        let band = UpcomingCalendarEvent.Band(title: "Standup", startsAt: .now, minutesUntil: 5, othersAhead: 0)
        #expect(SAOPeekGauge.eventTitle(for: .nextEvent(band)) == nil)
        #expect(SAOPeekGauge.sessionTitle(for: .nextEvent(band)) == nil)
    }

    @Test("Subject kind distinguishes approval, answer, and mitama alert")
    func subjectKindTokens() {
        let approval = IslandClosedBody.waiting(peekContent(elapsed: .justNow))
        #expect(SAOPeekGauge.subjectKind(for: approval) == "APP")

        let answerPeek = IslandPeekBand.Content(
            agent: "CODEX", subject: .session(.waitingForAnswer), elapsed: .minutes(3), othersWaiting: 0)
        let answer = IslandClosedBody.waiting(answerPeek)
        #expect(SAOPeekGauge.subjectKind(for: answer) == "ASK")

        let alertPeek = IslandPeekBand.Content(
            agent: IslandPeekBand.mitamaLabel, subject: .mitamaAlert, elapsed: .justNow, othersWaiting: 0)
        let urgent = IslandClosedBody.urgent(alertPeek)
        // 固定の英字 ALERT は出さない。知らせは「知らせ」と読める印で出す。
        #expect(SAOPeekGauge.subjectKind(for: urgent) == "NOTICE")

        let requestPeek = IslandPeekBand.Content(
            agent: "Grok", subject: .mitamaRequest(isApproval: false), elapsed: .justNow, othersWaiting: 0,
            headline: "旅程を決める")
        #expect(SAOPeekGauge.subjectKind(for: .waiting(requestPeek)) == "DECIDE")
        #expect(SAOPeekGauge.sessionTitle(for: .waiting(requestPeek)) == "旅程を決める")

        let event = IslandClosedBody.nextEvent(
            UpcomingCalendarEvent.Band(title: "Standup", startsAt: .now, minutesUntil: 5, othersAhead: 0))
        #expect(SAOPeekGauge.subjectKind(for: event) == nil)
    }

    @Test("Subject tint follows waiting phase colors")
    func subjectTintMatchesPhase() {
        let approval = IslandClosedBody.waiting(peekContent(elapsed: .justNow))
        #expect(SAOPeekGauge.subjectTint(for: approval) == IslandDesignPalette.Status.waitingForApproval)

        let answerPeek = IslandPeekBand.Content(
            agent: "GEMINI", subject: .session(.waitingForAnswer), elapsed: .justNow, othersWaiting: 0)
        let answer = IslandClosedBody.waiting(answerPeek)
        #expect(SAOPeekGauge.subjectTint(for: answer) == IslandDesignPalette.Status.waitingForAnswer)
    }

    @Test("Accessibility label names agent, kind, elapsed, and overflow count")
    func accessibilityLabelReadsFullPeek() {
        let peek = IslandPeekBand.Content(
            agent: "CLAUDE",
            subject: .session(.waitingForAnswer),
            elapsed: .minutes(12),
            othersWaiting: 2,
            sessionTitle: "Island peek title"
        )
        let body = IslandClosedBody.waiting(peek)
        let label = SAOPeekGauge.accessibilityLabel(for: body)
        #expect(label.contains("CLAUDE"))
        #expect(label.contains("Island peek title"))
        #expect(label.contains(LanguageManager.shared.t("session.answerNeeded")))
        #expect(label.contains(LanguageManager.shared.t("island.peek.waitingMinutes", 12)))
        #expect(label.contains(LanguageManager.shared.t("island.peek.moreWaiting", 2)))
    }

    @Test("A narrow urgent compact label is only the alert token, not the agent name")
    func compactShortWarningLabelDropsAgentName() {
        let alertPeek = IslandPeekBand.Content(
            agent: IslandPeekBand.mitamaLabel,
            subject: .mitamaAlert,
            elapsed: .minutes(4),
            othersWaiting: 0
        )
        let body = IslandClosedBody.urgent(alertPeek)
        let lang = LanguageManager.shared
        let expected = lang.language.resolvedCode == "en" ? "!" : lang.t("mitama.level.urgent")
        #expect(SAOPeekGauge.compactShortWarningLabel(for: body) == expected)
        #expect(SAOPeekGauge.compactShortWarningLabel(for: .waiting(alertPeek)) == nil)
    }

    @Test("Peek waiting bodies are flagged for the MacBook split tail")
    func peekWaitingBodyPredicate() {
        #expect(SAOPeekGauge.isPeekWaitingBody(.waiting(peekContent(elapsed: .justNow))))
        #expect(SAOPeekGauge.isPeekWaitingBody(.urgent(peekContent(elapsed: .justNow))))
        let band = UpcomingCalendarEvent.Band(title: "X", startsAt: .now, minutesUntil: 1, othersAhead: 0)
        #expect(!SAOPeekGauge.isPeekWaitingBody(.nextEvent(band)))
    }
}
