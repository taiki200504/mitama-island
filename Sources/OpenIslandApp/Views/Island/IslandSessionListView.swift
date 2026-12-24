import SwiftUI
import OpenIslandCore

private struct NotificationContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct SessionOverviewItem: Identifiable {
    let id: String
    let title: String
    let compactTitle: String
    let count: Int
    let tint: Color?
}

extension IslandPanelView {
    private var actionableSessionID: String? {
        model.islandSurface.sessionID
    }

    /// Whether the panel was opened by a notification (show only actionable session + footer).
    private var isNotificationMode: Bool {
        model.notchOpenReason == .notification && actionableSessionID != nil
    }

    private var maxSessionListHeight: CGFloat {
        model.settings.display.maxPanelHeight
    }

    private var cardFields: IslandSessionCardFields {
        IslandSessionCardFields(display: model.settings.display)
    }

    private var sessionListSideInset: CGFloat {
        usesNotchAwareOpenedHeader ? 46 : 16
    }

    var sessionList: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let referenceDate = context.date

            if isNotificationMode {
                // Sizes itself from its content, and scrolls once that content
                // outgrows what the panel can be. The panel's height comes from
                // an estimate first and a measurement second; when the two
                // disagree the last control in the card used to end up outside
                // the window with no way to reach it. Now the worst case is a
                // scroll rather than something unreachable.
                GeometryReader { geometry in
                AutoHeightScrollView(maxHeight: IslandChromeMetrics.notificationViewportHeight(
                    maxPanelHeight: model.settings.display.maxPanelHeight, availableHeight: max(0, geometry.size.height - 4)),
                    alignTopOnFirstMeasure: true) {
                    sessionListContent(referenceDate: referenceDate)
                }
                    .padding(.vertical, 2)
                    .onHover { hovering in
                        if hovering {
                            model.notePointerInsideIslandSurface()
                        } else {
                            model.handlePointerExitedIslandSurface()
                        }
                    }
                    .background(
                        GeometryReader { geo in
                            Color.clear.preference(
                                key: NotificationContentHeightKey.self,
                                value: geo.size.height
                            )
                        }
                    )
                    .onPreferenceChange(NotificationContentHeightKey.self) { height in
                        if height > 0 {
                            model.measuredNotificationContentHeight = height
                        }
                    }
                }
            } else {
                VStack(spacing: 0) {
                    sessionPanelHeader(referenceDate: referenceDate)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)

                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            sessionRowsContent(referenceDate: referenceDate)
                            IslandEcosystemSignalsStrip(model: model, sideInset: sessionListSideInset)
                            mitamaHumanTaskSection
                            mitamaProposalSection
                            mitamaFeedSection
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)

                    sessionPanelFooter
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private var mitamaHumanTaskSection: some View {
        let feed = model.mitamaFeed
        if !feed.humanTasks.isEmpty || feed.humanTaskMessage != nil {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    model.openMitamaHub(path: "/decide")
                } label: {
                    Text("外部からの依頼 \(feed.humanTasks.count)件")
                        .font(.islandText(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                ForEach(feed.humanTasks) { task in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("外部入力：\(task.originLabel) から届いた依頼です。金銭・法務・不可逆・対外操作の本人確認は引き続き必要です。MCP の不明な承認は一括許可しません。")
                                .font(.islandText(size: 11, weight: .medium))
                                .foregroundStyle(IslandDesignPalette.Status.waitingForAnswer)
                            // 会社の件は中身をアプリで見る（島の帯・一覧に写さない）。
                            if task.isCompany {
                                Text("会社の件です。中身は Hub で確認してください。")
                                    .font(.islandText(size: 11, weight: .medium))
                            } else {
                                Text(verbatim: task.body ?? "（本文なし）")
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            // Hub で「実行する」と答えたときに積まれるのは本文ではなくこちら。先に同じ文面を見せる。
                            if task.resumeAgent != "dots-dispatch",
                               let objective = task.resumeObjective,
                               !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text("実行内容")
                                    .font(.islandText(size: 11, weight: .semibold))
                                Text(verbatim: objective)
                                    .font(.islandText(size: 11, weight: .regular))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            // 島は本人のログインを持たない。判断の回答はログイン済みの Hub で行う(v305)。
                            Button("Hubで答える") { model.openMitamaHub(path: "/decide") }
                        }
                        .padding(.vertical, 8)
                    } label: {
                        // 誰から・何の印・何を聞いているか、の順で一行に出す。
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(task.originLabel) ・ \(task.islandKind == .approval ? "承認" : "決める")")
                                .font(.islandText(size: 10, weight: .semibold))
                                .opacity(0.6)
                            Text(verbatim: task.islandHeadline)
                                .font(.islandText(size: 12, weight: .semibold))
                                .lineLimit(2)
                            if let detail = task.islandDetail {
                                Text(verbatim: detail)
                                    .font(.islandText(size: 11, weight: .medium))
                                    .opacity(0.6)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                if let message = feed.humanTaskMessage {
                    Text(message).font(.islandText(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(V6Palette.paper)
            .padding(.horizontal, sessionListSideInset)
            .padding(.vertical, 10)
        }
    }

    /// 返事待ちの RSI 提案。通知より上に出す——通知は「読めば済む」もので、
    /// これは押さないと毎朝 urgent が来続けるものだから。
    @ViewBuilder
    private var mitamaProposalSection: some View {
        // 旗ではなく中身で出す。止めると coordinator が空にするので、
        // 二重に見張ると harness から値を置いた絵が撮れなくなる。
        let proposals = model.mitamaFeed.proposals
        if !proposals.isEmpty {
            VStack(spacing: 0) {
                ForEach(proposals) { proposal in
                    mitamaProposalRow(proposal)
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(V6Palette.paper.opacity(0.06))
                    .frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private func mitamaProposalRow(_ proposal: MitamaProposal) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(model.lang.t("mitama.proposal.age", proposal.ageDays))
                .font(.islandText(size: 10, weight: .semibold))
                .foregroundStyle(IslandDesignPalette.Status.waitingForAnswer)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    IslandDesignPalette.Status.waitingForAnswer.opacity(0.14),
                    in: Capsule()
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(model.lang.t("mitama.proposal.heading"))
                    .font(.islandText(size: 10, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.4))

                Text(proposal.text)
                    .font(.islandText(size: 12, weight: .medium))
                    .foregroundStyle(V6Palette.paper.opacity(0.88))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                mitamaProposalButton(model.lang.t("mitama.proposal.do"), tint: SAOGrammar.Palette.accentOrange) {
                    model.mitamaFeed.reply(to: proposal, .act)
                }
                mitamaProposalButton(model.lang.t("mitama.proposal.drop"), tint: V6Palette.paper.opacity(0.5)) {
                    model.mitamaFeed.reply(to: proposal, .drop)
                }
            }
            .padding(.top, 8)
        }
        .padding(.horizontal, sessionListSideInset)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func mitamaProposalButton(
        _ title: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.islandText(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(tint.opacity(0.12), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// mitama's own queue, above the agent sessions. Agents answer "what is
    /// running"; this answers "what is waiting on me", and that question
    /// outranks the first one.
    @ViewBuilder
    private var mitamaFeedSection: some View {
        let notifications = model.mitamaFeed.notifications
        if model.mitamaFeedEnabled, !notifications.isEmpty {
            VStack(spacing: 0) {
                ForEach(notifications) { notification in
                    Button {
                        // Opening the Hub is not answering: the row stays until the owner marks it read.
                        model.openMitamaHub(path: "/decide")
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(mitamaTint(for: notification.level))
                                .frame(width: 7, height: 7)
                                .padding(.top, 4)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(notification.title)
                                    .font(.islandText(size: 12.5, weight: .semibold))
                                    .foregroundStyle(V6Palette.paper.opacity(0.92))
                                    .lineLimit(1)

                                if !notification.body.isEmpty {
                                    Text(notification.body)
                                        .font(.islandText(size: 11, weight: .medium))
                                        .foregroundStyle(V6Palette.paper.opacity(0.5))
                                        .lineLimit(1)
                                }
                            }

                            Spacer(minLength: 8)

                            Text(model.lang.t("mitama.level.\(notification.level.rawValue)"))
                                .font(.islandText(size: 10, weight: .semibold))
                                .foregroundStyle(mitamaTint(for: notification.level))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(mitamaTint(for: notification.level).opacity(0.14), in: Capsule())
                        }
                        .padding(.horizontal, sessionListSideInset)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("既読にする") { model.mitamaFeed.markRead(notification) }
                    }
                }
                if let message = model.mitamaFeed.notificationMessage {
                    Text(message)
                        .font(.islandText(size: 11, weight: .medium))
                        .foregroundStyle(IslandDesignPalette.Status.waitingForApproval)
                        .padding(.horizontal, sessionListSideInset)
                        .padding(.vertical, 6)
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(V6Palette.paper.opacity(0.06))
                    .frame(height: 1)
            }
        }
    }

    private func mitamaTint(for level: MitamaNotification.Level) -> Color {
        switch level {
        case .urgent:
            return IslandDesignPalette.Status.waitingForApproval
        case .homework:
            return IslandDesignPalette.Status.waitingForAnswer
        case .digest, .info:
            return IslandDesignPalette.Status.idle
        }
    }

    @ViewBuilder
    private func sessionListContent(referenceDate: Date) -> some View {
        VStack(spacing: 0) {
            // この経路は通知モードでしか通らない（`sessionList` の分岐を見ること）。
            // ここに `!isNotificationMode` の枝を置くと、置いたものが一度も
            // 描かれない——mitama の行が長いあいだそうなっていた。

            if isNotificationMode, let session = model.activeIslandCardSession {
                let source = model.forwardedPaseoQuestionSource(sessionID: session.id)
                let sdk = sdkPresentation(for: session, forwardedSessionID: source?.childSessionID)
                IslandSessionRow(
                    session: session,
                    referenceDate: referenceDate,
                    stateIndicator: model.islandSessionStateIndicator,
                    completedStaleThreshold: model.completedStaleThreshold.seconds,
                    isActionable: true,
                    useDrawingGroup: model.notchStatus == .opened,
                    isInteractive: model.notchStatus == .opened,
                    presentation: .notification,
                    sideInset: sessionListSideInset,
                    cardFields: cardFields,
                    lang: model.lang,
                    paseoModeLabel: sdk.modeLabel,
                    submissionIsSending: sdk.isSending,
                    submissionIsResumeUnconfirmed: sdk.isResumeUnconfirmed,
                    submissionError: sdk.error,
                    submissionSuccess: sdk.success,
                    forwardedQuestionSourceTitle: source?.title ?? model.localCodexQuestionSourceTitle(sessionID: session.id),
                    onApprove: { model.approvePermission(for: session.id, action: $0, expectedRequestID: session.permissionRequest?.id) },
                    onResolveAll: session.jumpTarget?.terminalApp == "Paseo" ? nil : { model.resolveAllPendingApprovals($0) },
                    pendingApprovalCount: model.pendingApprovalSessions.count,
                    onAnswer: { model.answerQuestion(for: session.id, answer: $0, promptID: session.questionPrompt?.id) },
                    onReply: TerminalTextSender.canReply(to: session, enabled: model.completionReplyEnabled)
                        ? { model.replyToSession(session, text: $0) } : nil,
                    onExplicitJump: { model.jumpToSavedSession(id: session.id) },
                    onJump: { model.jumpToSession(session) },
                    onHide: { model.hideSessions(matching: $0) },
                    onOpenLog: model.conversationLogOpener(for: session),
                    onAutoApprove: { model.autoAnswerSessions(matching: $0) },
                    agentIconStyle: model.agentIconStyle,
                    shortcutHint: model.shortcutHints.isModifierHeld ? model.settings.shortcuts : nil,
                    isSwitcherHighlighted: model.switcher.highlightedID == session.id,
                    usesAutoNaming: model.settings.display.sessionAutoNaming,
                    authoritativePaseoTitle: model.authoritativePaseoTitle(sessionID: session.id)
                )
                .id(notificationCardIdentity(for: session))

                if model.islandListSessions.count > 1 {
                    Button {
                        let isCompletion = session.phase == .completed
                        model.expandNotificationToSessionList(clearExpansion: isCompletion)
                    } label: {
                        Text(model.lang.t("island.showAll", model.islandListSessions.count))
                            .font(.islandText(size: 10.5, weight: .medium))
                            .foregroundStyle(V6Palette.paper.opacity(0.36))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.horizontal, sessionListSideInset)
                            .padding(.top, 6)
                            .padding(.bottom, 2)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ForEach(model.islandSessionSections) { section in
                    VStack(alignment: .leading, spacing: 0) {
                        if model.islandSessionGroup != .none {
                            sessionSectionHeader(section)
                        }

                        ForEach(section.sessions) { session in
                            let source = model.forwardedPaseoQuestionSource(sessionID: session.id)
                            let sdk = sdkPresentation(for: session, forwardedSessionID: source?.childSessionID)
                            IslandSessionRow(
                                session: session,
                                referenceDate: referenceDate,
                                stateIndicator: model.islandSessionStateIndicator,
                                completedStaleThreshold: model.completedStaleThreshold.seconds,
                                isActionable: session.phase.requiresAttention || session.id == actionableSessionID,
                                useDrawingGroup: model.notchStatus == .opened,
                                isInteractive: model.notchStatus == .opened,
                                sideInset: sessionListSideInset,
                                cardFields: cardFields,
                                lang: model.lang,
                                paseoModeLabel: sdk.modeLabel,
                    submissionIsSending: sdk.isSending,
                    submissionIsResumeUnconfirmed: sdk.isResumeUnconfirmed,
                    submissionError: sdk.error,
                    submissionSuccess: sdk.success,
                    forwardedQuestionSourceTitle: source?.title ?? model.localCodexQuestionSourceTitle(sessionID: session.id),
                    onApprove: { model.approvePermission(for: session.id, action: $0, expectedRequestID: session.permissionRequest?.id) },
                                onResolveAll: session.jumpTarget?.terminalApp == "Paseo" ? nil : { model.resolveAllPendingApprovals($0) },
                                pendingApprovalCount: model.pendingApprovalSessions.count,
                                onAnswer: { model.answerQuestion(for: session.id, answer: $0, promptID: session.questionPrompt?.id) },
                                onReply: TerminalTextSender.canReply(to: session, enabled: model.completionReplyEnabled)
                                    ? { model.replyToSession(session, text: $0) } : nil,
                                onExplicitJump: { model.jumpToSavedSession(id: session.id) },
                    onJump: { model.jumpToSession(session) },
                                onDismiss: session.isRemote ? { model.dismissSession(session.id) } : nil,
                                onHide: { model.hideSessions(matching: $0) },
                    onOpenLog: model.conversationLogOpener(for: session),
                    onAutoApprove: { model.autoAnswerSessions(matching: $0) },
                    agentIconStyle: model.agentIconStyle,
                    shortcutHint: model.shortcutHints.isModifierHeld ? model.settings.shortcuts : nil,
                    isSwitcherHighlighted: model.switcher.highlightedID == session.id,
                    isGestureHighlighted: gestureHighlightSessionID == session.id,
                    usesAutoNaming: model.settings.display.sessionAutoNaming,
                    authoritativePaseoTitle: model.authoritativePaseoTitle(sessionID: session.id)
                            )
                        }
                    }
                }
            }

            if !isNotificationMode {
                sessionPanelFooter
            }
        }
    }

    private func sdkPresentation(for session: AgentSession, forwardedSessionID: String?) -> IslandSDKPresentation {
        let submitted = model.paseoSubmittedAnswer(
            for: session.id, promptID: session.questionPrompt?.id ?? session.permissionRequest?.id)
        let isConfirming = submitted.map { model.paseoConfirmingResumeSessionIDs.contains($0.displaySessionID) } ?? false
        return IslandSDKPresentation(sessionID: session.id, forwardedSessionID: forwardedSessionID,
            modeLabels: model.paseoModeLabels, sendingSessionIDs: model.paseoSendingSessionIDs,
            confirmingResumeSessionIDs: isConfirming ? [session.id] : [],
            errors: model.paseoErrors, successes: model.paseoSuccesses,
            isResumeUnconfirmed: submitted != nil && !isConfirming)
    }

    private func notificationCardIdentity(for session: AgentSession) -> String {
        switch session.phase {
        case .waitingForApproval:
            return "\(session.id)|approval|\(session.permissionRequest?.id.uuidString ?? "none")"
        case .waitingForAnswer:
            return "\(session.id)|question|\(session.questionPrompt?.id.uuidString ?? "none")"
        case .completed:
            return "\(session.id)|completed|\(session.updatedAt.timeIntervalSinceReferenceDate)"
        case .running:
            return "\(session.id)|running"
        }
    }

    @ViewBuilder
    private func sessionRowsContent(referenceDate: Date) -> some View {
        ForEach(IslandSessionPriority.allCases) { priority in
            let sections = model.islandSessionSections.compactMap { section -> IslandSessionSection? in
                let sessions = section.sessions.filter(priority.contains)
                return sessions.isEmpty ? nil : IslandSessionSection(id: section.id, title: section.title, sessions: sessions)
            }
            if !sections.isEmpty {
                Text(priority.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(V6Palette.paper.opacity(0.86))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, sessionListSideInset)
                    .padding(.top, 12).padding(.bottom, 6)
            }
            ForEach(sections) { section in
            VStack(alignment: .leading, spacing: 0) {
                if model.islandSessionGroup != .none {
                    sessionSectionHeader(section)
                }

                ForEach(section.sessions) { session in
                    let source = model.forwardedPaseoQuestionSource(sessionID: session.id)
                    let sdk = sdkPresentation(for: session, forwardedSessionID: source?.childSessionID)
                    IslandSessionRow(
                        session: session,
                        referenceDate: referenceDate,
                        stateIndicator: model.islandSessionStateIndicator,
                        completedStaleThreshold: model.completedStaleThreshold.seconds,
                        isActionable: session.phase.requiresAttention || session.id == actionableSessionID,
                        useDrawingGroup: model.notchStatus == .opened,
                        isInteractive: model.notchStatus == .opened,
                        sideInset: sessionListSideInset,
                        cardFields: cardFields,
                        lang: model.lang,
                        paseoModeLabel: sdk.modeLabel,
                    submissionIsSending: sdk.isSending,
                    submissionIsResumeUnconfirmed: sdk.isResumeUnconfirmed,
                    submissionError: sdk.error,
                    submissionSuccess: sdk.success,
                    forwardedQuestionSourceTitle: source?.title ?? model.localCodexQuestionSourceTitle(sessionID: session.id),
                    onApprove: { model.approvePermission(for: session.id, action: $0, expectedRequestID: session.permissionRequest?.id) },
                        onResolveAll: session.jumpTarget?.terminalApp == "Paseo" ? nil : { model.resolveAllPendingApprovals($0) },
                        pendingApprovalCount: model.pendingApprovalSessions.count,
                        onAnswer: { model.answerQuestion(for: session.id, answer: $0, promptID: session.questionPrompt?.id) },
                        onReply: TerminalTextSender.canReply(to: session, enabled: model.completionReplyEnabled)
                            ? { model.replyToSession(session, text: $0) } : nil,
                        onExplicitJump: { model.jumpToSavedSession(id: session.id) },
                    onJump: { model.jumpToSession(session) },
                        onDismiss: session.isRemote ? { model.dismissSession(session.id) } : nil,
                        onHide: { model.hideSessions(matching: $0) },
                    onOpenLog: model.conversationLogOpener(for: session),
                    onAutoApprove: { model.autoAnswerSessions(matching: $0) },
                    agentIconStyle: model.agentIconStyle,
                    shortcutHint: model.shortcutHints.isModifierHeld ? model.settings.shortcuts : nil,
                    isSwitcherHighlighted: model.switcher.highlightedID == session.id,
                    isGestureHighlighted: gestureHighlightSessionID == session.id,
                    usesAutoNaming: model.settings.display.sessionAutoNaming,
                    authoritativePaseoTitle: model.authoritativePaseoTitle(sessionID: session.id)
                    )
                }
            }
        }
        }
    }

    /// The list needs no "SESSIONS" label — the panel contains nothing else,
    /// and the 36pt it occupied cost a visible row on a 6-row list. The state
    /// counts stay, left-aligned where the label used to be.
    private func sessionPanelHeader(referenceDate: Date) -> some View {
        let overview = sessionOverviewItems(referenceDate: referenceDate)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    sessionOverviewView(overview, compact: false)
                    sessionOverviewView(overview, compact: true)
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, sessionListSideInset)
            .padding(.trailing, sessionListSideInset)
            .frame(height: 24)

            MitamaCompanionControls(model: model)
                .padding(.horizontal, sessionListSideInset)
        }
    }

    private var sessionPanelFooter: some View {
        Color.clear
            .frame(height: 10)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(V6Palette.paper.opacity(0.055))
                .frame(height: 1)
        }
    }

    private func sessionOverviewItems(referenceDate: Date) -> [SessionOverviewItem] {
        let sessions = model.islandListSessions
        guard !sessions.isEmpty else { return [] }

        let threshold = model.completedStaleThreshold.seconds
        let waiting = sessions.filter(\.phase.requiresAttention).count
        let running = sessions.filter { $0.phase == .running }.count
        let done = sessions.filter {
            $0.phase == .completed
                && !isIdleSessionOverviewItem($0, referenceDate: referenceDate, threshold: threshold)
        }.count
        let idle = sessions.filter {
            isIdleSessionOverviewItem($0, referenceDate: referenceDate, threshold: threshold)
        }.count

        return [
            SessionOverviewItem(id: "total", title: lang.t("island.sessionOverview.total"), compactTitle: "", count: sessions.count, tint: nil),
            SessionOverviewItem(id: "waiting", title: lang.t("island.sessionOverview.waiting"), compactTitle: lang.t("island.sessionOverview.waitingCompact"), count: waiting, tint: IslandDesignPalette.Status.waitingAggregate),
            SessionOverviewItem(id: "running", title: lang.t("island.sessionOverview.running"), compactTitle: lang.t("island.sessionOverview.runningCompact"), count: running, tint: IslandDesignPalette.Status.running),
            SessionOverviewItem(id: "done", title: lang.t("island.sessionOverview.done"), compactTitle: lang.t("island.sessionOverview.done"), count: done, tint: IslandDesignPalette.Status.completed),
            SessionOverviewItem(id: "idle", title: lang.t("island.sessionOverview.idle"), compactTitle: lang.t("island.sessionOverview.idle"), count: idle, tint: IslandDesignPalette.Status.idle),
        ].filter { $0.id == "total" || $0.count > 0 }
    }

    private func isIdleSessionOverviewItem(
        _ session: AgentSession,
        referenceDate: Date,
        threshold: TimeInterval
    ) -> Bool {
        guard session.phase == .completed else { return false }
        return session.isStaleCompletedForIsland(at: referenceDate, threshold: threshold)
            || session.islandPresence(at: referenceDate) == .inactive
    }

    private func sessionOverviewView(_ items: [SessionOverviewItem], compact: Bool) -> some View {
        HStack(spacing: compact ? 7 : 9) {
            ForEach(items) { item in
                sessionOverviewMetric(item, compact: compact)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func sessionOverviewMetric(_ item: SessionOverviewItem, compact: Bool) -> some View {
        HStack(spacing: 4) {
            if let tint = item.tint {
                Circle()
                    .fill(tint)
                    .frame(width: 5.5, height: 5.5)
            }

            Text(sessionOverviewMetricTitle(item, compact: compact))
                .font(.islandMono(size: 10.5, weight: .semibold))
                .foregroundStyle(item.tint == nil ? V6Palette.paper.opacity(0.34) : V6Palette.paper.opacity(0.48))
        }
    }

    private func sessionOverviewMetricTitle(_ item: SessionOverviewItem, compact: Bool) -> String {
        if item.id == "total" {
            return compact ? "\(item.count)" : "\(item.count) \(item.title)"
        }

        return "\(item.count) \(compact ? item.compactTitle : item.title)"
    }

    private func sessionSectionHeader(_ section: IslandSessionSection) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(sectionTint(for: section))
                .frame(width: 7, height: 7)
            Text(sessionSectionTitle(for: section))
                .saoCaps(size: 10.5, text: sessionSectionTitle(for: section))
                .foregroundStyle(sectionLabelColor(for: section))
            Text("\(section.sessions.count)")
                .font(.islandMono(size: 10.5, weight: .medium))
                .foregroundStyle(V6Palette.paper.opacity(0.4))
            Spacer(minLength: 0)
        }
        .padding(.leading, sessionListSideInset)
        .padding(.trailing, sessionListSideInset)
        .padding(.top, 10)
        .padding(.bottom, 7)
        .background(V6Palette.paper.opacity(0.008))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(V6Palette.paper.opacity(0.055))
                .frame(height: 1)
        }
    }

    private func sectionTint(for section: IslandSessionSection) -> Color {
        guard let first = section.sessions.first else { return IslandDesignPalette.Status.idle }
        if section.id == "state-idle" { return IslandDesignPalette.Status.idle }
        return IslandDesignPalette.Status.tint(for: first.phase)
    }

    private func sessionSectionTitle(for section: IslandSessionSection) -> String {
        if section.title.hasPrefix("island.") {
            return lang.t(section.title)
        }
        return section.title
    }

    private func sectionLabelColor(for section: IslandSessionSection) -> Color {
        switch section.id {
        case "state-approval":
            return IslandDesignPalette.Status.waitingForApproval.opacity(0.86)
        case "state-answer":
            return IslandDesignPalette.Status.waitingForAnswer.opacity(0.86)
        default:
            return V6Palette.paper.opacity(0.7)
        }
    }

}
