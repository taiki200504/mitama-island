import OpenIslandCore
import SwiftUI

/// Keyboard assignments for the panel and the session switcher.
///
/// The five assignable actions fire for real while the panel is expanded,
/// registered through Carbon so no Accessibility permission is needed and the
/// user keeps typing in their terminal. The three fixed keys below them still
/// require the panel to take focus, which it deliberately does not, so those
/// rows stay marked.
struct ShortcutsSettingsPane: View {
    var model: AppModel

    private var lang: LanguageManager { model.lang }
    private var shortcuts: ShortcutSettings { model.settings.shortcuts }

    var body: some View {
        SettingsPane(tab: .shortcuts) {
            globalSection
            switcherSection
            cameraGestureSection
            voiceAnswerSection
            earshotSection
            meetingCaptureSection
            linkstartSection
            clipboardSection
            panelSection
            resetSection
        }
    }

    private var cameraGesture: CameraGestureSettings { model.settings.cameraGesture }

    /// Carbon registers a key macOS has already reserved and reports success,
    /// then the key never arrives. Saying so here is the difference between a
    /// shortcut the user can fix and one that is simply dead.
    private var triggerIsClaimed: Bool {
        model.panelHotkeys?.touchlessActivationIsClaimedBySystem ?? false
    }

    /// Filed under shortcuts because a key is what starts it. The camera only
    /// runs inside the few seconds that key opens, so this is a shortcut with a
    /// second step rather than a background watcher.
    private var cameraGestureSection: some View {
        Section {
            SettingsToggleRow(
                title: lang.t("settings.camera.enabled"),
                help: lang.t("settings.camera.enabled.help"),
                isOn: Binding(
                    get: { cameraGesture.isEnabled },
                    set: {
                        cameraGesture.isEnabled = $0
                        if !$0 { model.cameraActivation.stop() }
                        model.panelHotkeys?.touchlessActivationEnabled = $0
                        model.panelHotkeys?.startPersistentBindings()
                    }
                )
            )

            if cameraGesture.isEnabled {
                SettingsRow(
                    title: lang.t("settings.camera.trigger"),
                    help: triggerIsClaimed ? lang.t("settings.camera.trigger.claimed") : nil
                ) {
                    ShortcutKeyChip(label: TouchlessActivationTrigger.displayLabel)
                }

                SettingsToggleRow(
                    title: lang.t("settings.camera.answersByPalm"),
                    help: lang.t("settings.camera.answersByPalm.help"),
                    isOn: Binding(
                        get: { cameraGesture.answersByPalm },
                        set: {
                            cameraGesture.answersByPalm = $0
                            model.refreshSustainedCamera()
                        }
                    )
                )

                if cameraGesture.answersByPalm {
                    SettingsToggleRow(
                        title: lang.t("settings.camera.staysOpen"),
                        help: lang.t("settings.camera.staysOpen.help"),
                        isOn: Binding(
                            get: { cameraGesture.staysOpen },
                            set: {
                                cameraGesture.staysOpen = $0
                                model.refreshSustainedCamera()
                            }
                        )
                    )
                }

                rehearsalRow

                SettingsRow(
                    title: lang.t("settings.camera.sensitivity"),
                    help: lang.t("settings.camera.sensitivity.help")
                ) {
                    Picker("", selection: Binding(
                        get: { cameraGesture.sensitivity },
                        set: { cameraGesture.sensitivity = $0 }
                    )) {
                        ForEach(GestureSensitivity.allCases, id: \.self) { level in
                            Text(lang.t(level.labelKey)).tag(level)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
        } header: {
            Text(lang.t("settings.camera.section"))
        } footer: {
            Text(lang.t("settings.camera.section.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// ポーズを覚えるための場所。押すと 20 秒だけカメラを開き、認識した
    /// ものをここに並べる。島は開かない——当たったかどうかだけを返す。
    private var rehearsalRow: some View {
        let rehearsal = model.gestureRehearsal
        return SettingsRow(
            title: lang.t("settings.camera.rehearse"),
            help: lang.t("settings.camera.rehearse.help")
        ) {
            VStack(alignment: .trailing, spacing: 8) {
                Button(rehearsal.isRunning
                    ? lang.t("settings.camera.rehearse.stop")
                    : lang.t("settings.camera.rehearse.start")
                ) {
                    if rehearsal.isRunning {
                        model.endGestureRehearsal()
                    } else {
                        model.beginGestureRehearsal()
                    }
                }

                if rehearsal.isRunning || !rehearsal.entries.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        if rehearsal.entries.isEmpty {
                            Text(lang.t("settings.camera.rehearse.waiting"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(rehearsal.entries) { entry in
                            HStack(spacing: 6) {
                                Text(lang.t(entry.sighting.labelKey))
                                Text(entry.at, style: .relative)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .font(.caption)
                        }
                    }
                    .animation(.easeOut(duration: 0.15), value: rehearsal.entries)
                }
            }
        }
    }

    private var globalSection: some View {
        Section(lang.t("settings.shortcuts.section.global")) {
            SettingsToggleRow(
                title: lang.t("settings.shortcuts.enabled"),
                help: lang.t("settings.shortcuts.enabled.help"),
                isOn: Binding(
                    get: { shortcuts.keyboardShortcutsEnabled },
                    set: {
                        shortcuts.keyboardShortcutsEnabled = $0
                        model.panelHotkeys?.setEnabled($0, panelIsExpanded: model.notchStatus == .opened)
                    }
                )
            )

            SettingsPickerRow(
                title: lang.t("settings.shortcuts.modifier"),
                help: lang.t("settings.shortcuts.modifier.help"),
                selection: Binding(
                    get: { shortcuts.modifier },
                    set: { shortcuts.modifier = $0 }
                )
            ) {
                ForEach(ShortcutModifier.allCases, id: \.self) { modifier in
                    Text("\(modifier.symbol)  \(lang.t(modifier.labelKey))").tag(modifier)
                }
            }
            .onChange(of: shortcuts.modifier) { _, newValue in
                model.shortcutHints.start(modifier: newValue)
                model.panelHotkeys?.settingsDidChange(panelIsExpanded: model.notchStatus == .opened)
            }

            SettingsRow(
                title: lang.t("settings.shortcuts.hints"),
                help: lang.t("settings.shortcuts.hints.help"),
                availability: model.shortcutHints.hasAccessibilityPermission
                    ? .ready
                    : .unsupported(reasonKey: "settings.shortcuts.hints.noPermission")
            )
        }
    }

    private var switcherSection: some View {
        Section(lang.t("settings.shortcuts.section.switcher")) {
            SettingsRow(
                title: lang.t("settings.shortcuts.openSwitcher"),
                help: lang.t("settings.shortcuts.openSwitcher.help")
            ) {
                ShortcutKeyChip(label: "\(shortcuts.modifier.symbol)`")
            }

            SettingsToggleRow(
                title: lang.t("settings.shortcuts.reverseSwitcher"),
                help: lang.t("settings.shortcuts.reverseSwitcher.help"),
                isOn: Binding(
                    get: { shortcuts.reverseSwitcherEnabled },
                    set: {
                        shortcuts.reverseSwitcherEnabled = $0
                        model.panelHotkeys?.startPersistentBindings()
                    }
                )
            )
        }
    }

    /// Letters this keyboard layout cannot produce, or that two actions share.
    /// Either way the shortcut will not fire, and the row says so.
    private var unresolvable: Set<PanelShortcutAction> {
        Set(model.panelHotkeys?.unresolvableActions() ?? [])
    }

    private var voiceCommand: VoiceCommandSettings { model.settings.voiceCommand }

    private var voiceTriggerIsClaimed: Bool {
        SystemHotkeys.isClaimed(
            keyCode: VoiceAnswerTrigger.keyCode,
            modifiers: VoiceAnswerTrigger.modifiers,
            in: SystemHotkeys.current()
        )
    }

    /// Next to the camera gesture: both are ways of answering the island
    /// without reaching for it, and both are a key plus a few seconds.
    private var voiceAnswerSection: some View {
        Section {
            SettingsToggleRow(
                title: lang.t("settings.audio.builtInMic"),
                help: lang.t("settings.audio.builtInMic.help"),
                isOn: Binding(
                    get: { voiceCommand.prefersBuiltInMicrophone },
                    set: { voiceCommand.prefersBuiltInMicrophone = $0 }
                )
            )

            SettingsToggleRow(
                title: lang.t("settings.voice.enabled"),
                help: lang.t("settings.voice.enabled.help"),
                isOn: Binding(
                    get: { voiceCommand.isEnabled },
                    set: {
                        voiceCommand.isEnabled = $0
                        if !$0 { model.voiceAnswer.stop() }
                        model.panelHotkeys?.voiceAnswerEnabled = $0
                        model.panelHotkeys?.startPersistentBindings()
                    }
                )
            )

            if voiceCommand.isEnabled {
                SettingsRow(
                    title: lang.t("settings.voice.trigger"),
                    help: voiceTriggerIsClaimed ? lang.t("settings.voice.trigger.claimed") : nil
                ) {
                    ShortcutKeyChip(label: VoiceAnswerTrigger.displayLabel)
                }
            }
        } header: {
            Text(lang.t("settings.voice.section"))
        } footer: {
            Text(lang.t("settings.voice.section.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var earshot: AmbientListenSettings { model.settings.ambientListen }

    /// Under "answer by voice" because it is the same organ, but it is its own
    /// switch: that one opens the microphone for eight seconds, this one keeps
    /// it open. Nobody should get the second by agreeing to the first.
    private var earshotSection: some View {
        Section {
            SettingsToggleRow(
                title: lang.t("settings.earshot.enabled"),
                help: lang.t("settings.earshot.enabled.help"),
                isOn: Binding(
                    get: { earshot.isEnabled },
                    set: {
                        earshot.markLocalListenChange()
                        earshot.isEnabled = $0
                        model.earshot.settingsChanged()
                    }
                )
            )

            if earshot.isEnabled {
                SettingsToggleRow(
                    title: lang.t("settings.earshot.liveTranscription"),
                    help: lang.t("settings.earshot.liveTranscription.help"),
                    isOn: Binding(
                        get: { earshot.liveTranscriptionEnabled },
                        set: {
                            earshot.liveTranscriptionEnabled = $0
                            model.earshot.settingsChanged()
                        }
                    )
                )
                SettingsToggleRow(
                    title: lang.t("settings.earshot.pauseCalls"),
                    help: lang.t("settings.earshot.pauseCalls.help"),
                    isOn: Binding(
                        get: { earshot.pauseDuringCalls },
                        set: { earshot.pauseDuringCalls = $0 }
                    )
                )
                SettingsToggleRow(
                    title: lang.t("settings.earshot.includeRemoteCallAudio"),
                    help: lang.t("settings.earshot.includeRemoteCallAudio.help"),
                    isOn: Binding(
                        get: { earshot.includeRemoteCallAudio },
                        set: {
                            earshot.includeRemoteCallAudio = $0
                            model.earshot.restartCaptureIfRunning()
                        }
                    )
                )
            }
        } header: {
            Text(lang.t("settings.earshot.section"))
        } footer: {
            Text(lang.t("settings.earshot.section.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var meetingCapture: MeetingCaptureSettings { model.settings.meetingCapture }

    /// Separate from earshot: earshot pauses during calls, this records them —
    /// only while a meeting is detected, with a red mark on the island the
    /// whole time. The lists are plain text, one entry per line.
    private var meetingCaptureSection: some View {
        Section {
            SettingsToggleRow(
                title: lang.t("settings.meeting.enabled"),
                help: lang.t("settings.meeting.enabled.help"),
                isOn: Binding(
                    get: { meetingCapture.isEnabled },
                    set: {
                        meetingCapture.isEnabled = $0
                        model.meetingCapture.settingsChanged()
                    }
                )
            )

            if meetingCapture.isEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("settings.meeting.doNotRecord"))
                    TextField(
                        lang.t("settings.meeting.doNotRecord.placeholder"),
                        text: Binding(
                            get: { meetingCapture.doNotRecordText },
                            set: { meetingCapture.doNotRecordText = $0 }
                        ),
                        axis: .vertical
                    )
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                    Text(lang.t("settings.meeting.doNotRecord.help"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(lang.t("settings.meeting.company"))
                    TextField(
                        lang.t("settings.meeting.company.keywords"),
                        text: Binding(
                            get: { meetingCapture.companyKeywordsText },
                            set: { meetingCapture.companyKeywordsText = $0 }
                        ),
                        axis: .vertical
                    )
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    TextField(
                        lang.t("settings.meeting.company.domains"),
                        text: Binding(
                            get: { meetingCapture.companyDomainsText },
                            set: { meetingCapture.companyDomainsText = $0 }
                        ),
                        axis: .vertical
                    )
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    Text(lang.t("settings.meeting.company.help"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsRow(title: lang.t("settings.meeting.inbox"), help: lang.t("settings.meeting.inbox.help")) {
                    TextField(
                        MeetingCaptureSettings.Defaults.inboxPath,
                        text: Binding(
                            get: { meetingCapture.inboxPath },
                            set: { meetingCapture.inboxPath = $0 }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                }
            }
        } header: {
            Text(lang.t("settings.meeting.section"))
        } footer: {
            Text(lang.t("settings.meeting.section.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var linkstartTriggerIsClaimed: Bool {
        SystemHotkeys.isClaimed(
            keyCode: LinkstartTrigger.keyCode,
            modifiers: LinkstartTrigger.modifiers,
            in: SystemHotkeys.current()
        )
    }

    /// The one shortcut here that does nothing useful, which is the point.
    private var linkstartSection: some View {
        Section {
            SettingsToggleRow(
                title: lang.t("settings.linkstart.enabled"),
                help: lang.t("settings.linkstart.enabled.help"),
                isOn: Binding(
                    get: { model.settings.display.playsLinkstart },
                    set: {
                        model.settings.display.playsLinkstart = $0
                        model.panelHotkeys?.linkstartEnabled = $0
                        model.panelHotkeys?.startPersistentBindings()
                    }
                )
            )

            if model.settings.display.playsLinkstart {
                SettingsRow(
                    title: lang.t("settings.linkstart.trigger"),
                    help: linkstartTriggerIsClaimed ? lang.t("settings.linkstart.trigger.claimed") : nil
                ) {
                    ShortcutKeyChip(label: LinkstartTrigger.displayLabel)
                }

                SettingsToggleRow(
                    title: lang.t("settings.linkstart.waitsForPhrase"),
                    help: lang.t("settings.linkstart.waitsForPhrase.help"),
                    isOn: Binding(
                        get: { model.settings.display.linkstartWaitsForPhrase },
                        set: { model.settings.display.linkstartWaitsForPhrase = $0 }
                    )
                )
            }
        } header: {
            Text(lang.t("settings.linkstart.section"))
        } footer: {
            Text(lang.t("settings.linkstart.section.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var clipboardTriggerIsClaimed: Bool {
        SystemHotkeys.isClaimed(
            keyCode: ClipboardOpenTrigger.keyCode,
            modifiers: ClipboardOpenTrigger.modifiers,
            in: SystemHotkeys.current()
        )
    }

    /// Only shown once the clipboard history itself is switched on (in the
    /// Display pane) — a shortcut for a feature that isn't running has
    /// nothing to open.
    @ViewBuilder
    private var clipboardSection: some View {
        if model.settings.clipboard.enabled {
            Section {
                SettingsRow(
                    title: lang.t("settings.clipboard.trigger"),
                    help: clipboardTriggerIsClaimed ? lang.t("settings.clipboard.trigger.claimed") : nil
                ) {
                    ShortcutKeyChip(label: ClipboardOpenTrigger.displayLabel)
                }
            } header: {
                Text(lang.t("settings.clipboard.section"))
            }
        }
    }

    private var panelSection: some View {
        Section {
            ForEach(PanelShortcutAction.allCases, id: \.self) { action in
                ShortcutAssignmentRow(
                    title: lang.t(action.labelKey),
                    modifier: shortcuts.modifier,
                    keyLabel: shortcuts.key(for: action),
                    onAssign: {
                        shortcuts.setKey($0, for: action)
                        model.panelHotkeys?.settingsDidChange(panelIsExpanded: model.notchStatus == .opened)
                    }
                )
                .help(
                    unresolvable.contains(action)
                        ? lang.t("settings.shortcuts.unresolvable")
                        : ""
                )
            }

        } header: {
            Text(lang.t("settings.shortcuts.section.panel"))
        } footer: {
            Text(lang.t("settings.shortcuts.section.panel.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var resetSection: some View {
        Section {
            Button(lang.t("settings.shortcuts.reset")) {
                shortcuts.resetToDefaults()
                model.panelHotkeys?.settingsDidChange(panelIsExpanded: model.notchStatus == .opened)
            }
            .disabled(!shortcuts.isCustomised)
        }
    }
}
