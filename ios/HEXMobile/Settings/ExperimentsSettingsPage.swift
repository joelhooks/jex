import SwiftUI

/// Settings › Labs: the experiments Jex keeps, grouped by domain (Dictation, Keyboard layout,
/// Typing), off until turned on, except Learn where I tap (Adaptive touch), which is on until
/// turned off. They live in the App Group so the keyboard reads them too. The rest were
/// promoted or pinned off (`RetiredLabs`).
struct ExperimentsSettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revision = 0
    @State private var cleanupAvailability = AppleIntelligenceCleanupAvailability.current
    @State private var adaptiveTouchStatus = AdaptiveTouchStatus.sessionOnly
    @State private var showingDiagnostics = false
    @State private var checkingAstra = false
    @State private var astraUnavailable = false
    @State private var confirmingAstra = false
    @State private var confirmingStream = false
    @State private var checkingStream = false
    @State private var streamUnavailable = false
    @State private var confirmingPhrases = false
    @State private var checkingPhrases = false
    @State private var phrasesUnavailable = false
    @State private var confirmingWork = false
    @State private var checkingWork = false
    @State private var workUnavailable = false
    @State private var confirmingTouchReset = false

    private func toggleBinding(_ get: @escaping () -> Bool, _ set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(
            get: {
                _ = revision
                return get()
            },
            set: { value in
                set(value)
                revision += 1
            }
        )
    }

    private func keyboardBinding(_ keyPath: WritableKeyPath<FullKeyboardSettings, Bool>) -> Binding<Bool> {
        toggleBinding(
            { FullKeyboardSettings()[keyPath: keyPath] },
            {
                var current = FullKeyboardSettings()
                current[keyPath: keyPath] = $0
            }
        )
    }

    /// Adaptive touch as the keyboard runs it: on until turned off, though without Full
    /// Access only once turned on here (`AdaptiveTouchSettings.isEnabled(fullAccess:)`).
    private var adaptiveTouchOn: Bool {
        _ = revision
        return AdaptiveTouchSettings().isEnabled(fullAccess: KeyboardBridge().fullAccessSeenAt != nil)
    }

    private var astraEnabled: Bool {
        _ = revision
        return AstraDictation().isEnabled
    }

    private var suggestionBlocksOn: Bool {
        _ = revision
        return SuggestionBlockSettings().isEnabled
    }

    private var keyboardThemesOn: Bool {
        _ = revision
        return FullKeyboardSettings().keyboardThemesEnabled
    }

    var body: some View {
        SettingsPageScaffold(title: "Labs") {
            dictationSection
            layoutSection
            typingSection

            // Testers tell the team how an experiment went (absent without a report key).
            if Feedback.isAvailable {
                SettingsCard {
                    FeedbackRow(screen: "Settings › Labs", dictation: DictationController.shared)
                }
                .padding(.top, 8)
            }
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: adaptiveTouchOn)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: keyboardThemesOn)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: suggestionBlocksOn)
        .onAppear {
            cleanupAvailability = AppleIntelligenceCleanupAvailability.current
            refreshAdaptiveTouchStatus()
            revision += 1
        }
    }

    private var workRow: some View {
        SettingsToggleRow(
            title: String(localized: "Work context"),
            detail: checkingWork ? String(localized: "Checking the work profile…")
                : String(localized: "Use your relay’s names, projects and technical terms. Dictate for up to 60 seconds."),
            isOn: toggleBinding({ AstraDictation().usesWorkContext }, { on in
                if on { confirmingWork = true } else { AstraDictation().usesWorkContext = false }
            })
        )
        .disabled(checkingWork || checkingStream || checkingPhrases)
        .task(id: checkingWork) {
            guard checkingWork else { return }
            let lab = AstraDictation()
            let ready = await lab.ready(streaming: lab.streamsAudio, phrases: lab.transcribesPhrases, context: true)
            guard !Task.isCancelled else { return }
            checkingWork = false
            if ready && lab.isEnabled {
                lab.usesWorkContext = true
                revision += 1
            } else {
                workUnavailable = true
            }
        }
        .alert("Share your work profile with OpenAI?", isPresented: $confirmingWork) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") { checkingWork = true }
        } message: {
            Text(AstraDictation.workDisclosure)
        }
        .alert("Work context unavailable", isPresented: $workUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check Tailscale and the work profile on your relay. Astra can still transcribe without it.")
        }
    }

    private var streamRow: some View {
        SettingsToggleRow(
            title: String(localized: "Stream while speaking"),
            detail: checkingStream ? String(localized: "Checking the private server…")
                : String(localized: "Upload audio to your private server as you speak."),
            isOn: toggleBinding({ AstraDictation().streamsAudio }, { on in
                if on { confirmingStream = true } else { AstraDictation().streamsAudio = false }
            })
        )
        .disabled(checkingStream || checkingPhrases || checkingWork)
        .task(id: checkingStream) {
            guard checkingStream else { return }
            let ready = await AstraDictation().ready(streaming: true)
            guard !Task.isCancelled else { return }
            checkingStream = false
            if ready {
                AstraDictation().streamsAudio = true
                revision += 1
            } else {
                streamUnavailable = true
            }
        }
        .alert("Stream to your private server?", isPresented: $confirmingStream) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") { checkingStream = true }
        } message: {
            Text(AstraDictation().streamDisclosure)
        }
        .alert("Streaming unavailable", isPresented: $streamUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check Tailscale and your relay version. Astra will still try after you stop.")
        }
    }

    private var phraseRow: some View {
        SettingsToggleRow(
            title: String(localized: "Transcribe during pauses"),
            detail: checkingPhrases ? String(localized: "Checking the private server…")
                : String(localized: "Give Astra a head start at pauses. You get one transcript after you stop. The last words can still take a few seconds."),
            isOn: toggleBinding({ AstraDictation().transcribesPhrases }, { on in
                if on { confirmingPhrases = true } else { AstraDictation().transcribesPhrases = false }
            })
        )
        .disabled(checkingPhrases || checkingWork)
        .task(id: checkingPhrases) {
            guard checkingPhrases else { return }
            let lab = AstraDictation()
            let ready = await lab.ready(phrases: true)
            guard !Task.isCancelled else { return }
            checkingPhrases = false
            if ready && lab.streamsAudio {
                lab.transcribesPhrases = true
                revision += 1
            } else {
                phrasesUnavailable = true
            }
        }
        .alert("Send phrases to OpenAI before you stop?", isPresented: $confirmingPhrases) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") { checkingPhrases = true }
        } message: {
            Text(AstraDictation().phraseDisclosure)
        }
        .alert("Phrase transcription unavailable", isPresented: $phrasesUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check Tailscale and your relay version. Astra will still try after you stop.")
        }
    }

    @ViewBuilder
    private var dictationSection: some View {
        SettingsSectionHeader(title: "Dictation")

        SettingsCard {
            if AstraDictation.endpoint != nil {
                SettingsToggleRow(
                    title: String(localized: "Astra dictation"),
                    detail: checkingAstra ? String(localized: "Checking the private server…") : String(localized: "Prefer Astra for short dictations, including auto-start. Tap the cloud or phone icon to see which engine ran."),
                    isOn: toggleBinding({ AstraDictation().isEnabled }, { on in
                        if on { confirmingAstra = true } else { AstraDictation().isEnabled = false }
                    })
                )
                .disabled(checkingAstra || checkingStream || checkingPhrases || checkingWork)
                .task(id: checkingAstra) {
                    guard checkingAstra else { return }
                    let ready = await AstraDictation().ready()
                    guard !Task.isCancelled else { return }
                    checkingAstra = false
                    if ready {
                        AstraDictation().isEnabled = true
                        revision += 1
                    } else {
                        astraUnavailable = true
                    }
                }
                .alert("Can’t reach your private server", isPresented: $astraUnavailable) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("Check Tailscale and try again. Dictation is still on this iPhone.")
                }
                .alert("Send dictation audio to OpenAI?", isPresented: $confirmingAstra) {
                    Button("Cancel", role: .cancel) {}
                    Button("Turn On") { checkingAstra = true }
                } message: {
                    Text("Dictations up to 30 seconds, including auto-start and shortcuts, go through your private server to OpenAI. Your proxy may log audio or text, even on failure. Jex shares timing and outcome with your server. Incognito stays on this iPhone.")
                }
                SettingsDivider()
                if astraEnabled {
                    workRow
                    SettingsDivider()
                    streamRow
                    SettingsDivider()
                    if AstraDictation().streamsAudio {
                        phraseRow
                        SettingsDivider()
                    }
                    Button { showingDiagnostics = true } label: {
                        SettingsLinkLabel(title: String(localized: "Astra diagnostics"))
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: $showingDiagnostics) { AstraDiagnosticsView() }
                    SettingsDivider()
                }
            }

            SettingsToggleRow(
                title: String(localized: "Voice isolation"),
                detail: String(localized: "Lets Mic Mode in Control Center isolate your voice. Other audio may go quiet, and Bluetooth headphones may drop to call quality while you dictate."),
                isOn: toggleBinding(
                    { VoiceIsolationSettings().isEnabled },
                    { VoiceIsolationSettings().isEnabled = $0 }
                )
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Clean up with Apple Intelligence"),
                detail: cleanupAvailability.reason ?? String(localized: "Fixes misheard words on device"),
                isOn: toggleBinding(
                    { AppleIntelligenceCleanupSettings().isEnabled },
                    { AppleIntelligenceCleanupSettings().isEnabled = $0 }
                )
            )
            .disabled(!cleanupAvailability.isAvailable)
        }
    }

    @ViewBuilder
    private var layoutSection: some View {
        SettingsSectionHeader(title: "Keys")

        SettingsCard {
            SettingsToggleRow(
                title: String(localized: "Comma and period keys"),
                detail: String(localized: "Comma and period beside the space bar"),
                isOn: keyboardBinding(\.commaPeriodKeys)
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Key colors"),
                isOn: keyboardBinding(\.keyboardThemesEnabled)
            )

            if keyboardThemesOn {
                SettingsDivider()
                KeyboardThemeRow(
                    theme: Binding(
                        get: {
                            _ = revision
                            return FullKeyboardSettings().keyboardTheme
                        },
                        set: { value in
                            FullKeyboardSettings().keyboardTheme = value
                            revision += 1
                        }
                    )
                )
            }
        }
    }

    @ViewBuilder
    private var typingSection: some View {
        SettingsSectionHeader(title: "Typing")

        SettingsCard {
            SettingsToggleRow(
                title: String(localized: "Learn where I tap"),
                detail: String(localized: "Moves each key's target to where you actually tap it"),
                isOn: toggleBinding(
                    { AdaptiveTouchSettings().isEnabled(fullAccess: KeyboardBridge().fullAccessSeenAt != nil) },
                    { enabled in
                        AdaptiveTouchSettings().isEnabled = enabled
                        refreshAdaptiveTouchStatus()
                    }
                )
            )

            if adaptiveTouchOn {
                Text(adaptiveTouchStatusText)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("adaptive-touch-status")

                SettingsDivider()

                // Jex: upstream's Labs › Shift key targets (adaptive hit-testing) isn't offered; it
                // stays off (`FullKeyboardSettings.adaptiveTouchHitTest`) until it earns a default.

                Button {
                    confirmingTouchReset = true
                } label: {
                    Text("Reset touch learning")
                        .font(.body)
                        .foregroundStyle(HexTheme.danger)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .confirmationDialog("Reset touch learning?", isPresented: $confirmingTouchReset, titleVisibility: .visible) {
                    Button("Reset touch learning", role: .destructive) {
                        AdaptiveTouchSettings().requestReset()
                        refreshAdaptiveTouchStatus()
                    }
                }
            }

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Two-thumb selection"),
                detail: String(localized: "While you hold the space bar to move the cursor, a second thumb selects text"),
                isOn: keyboardBinding(\.twoThumbSelection)
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Steadier key haptics"),
                detail: String(localized: "A different way to play key taps. Try it if taps drop while you type fast."),
                isOn: keyboardBinding(\.coreHapticsKeyTicks)
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Pull down to undo autocorrect"),
                detail: String(localized: "Drag down from the suggestion bar right after a correction to put your word back"),
                isOn: keyboardBinding(\.pullDownToUndoAutocorrect)
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Emoji shortcodes"),
                detail: String(localized: "Type a colon and a name, like :pizza, to pick an emoji"),
                isOn: keyboardBinding(\.emojiShortcodes)
            )

            SettingsDivider()

            SettingsToggleRow(
                title: String(localized: "Don't suggest words"),
                detail: String(localized: "Hold a suggested word to stop the keyboard offering it"),
                isOn: toggleBinding(
                    { SuggestionBlockSettings().isEnabled },
                    { SuggestionBlockSettings().isEnabled = $0 }
                )
            )

            if suggestionBlocksOn {
                SuggestionBlocksEditor()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    private var adaptiveTouchStatusText: String {
        switch adaptiveTouchStatus {
        case .sessionOnly:
            String(localized: "Without Full Access, resets when the keyboard closes")
        case .learning(let taps):
            String(localized: "Learning: \(taps) of \(AdaptiveTouchModel.activeTaps) taps")
        case .active:
            String(localized: "Active, using your own key centers")
        }
    }

    private func refreshAdaptiveTouchStatus() {
        adaptiveTouchStatus = SettingsSnapshotFixture.adaptiveTouchStatus
            ?? AdaptiveTouchStatus.current(fullAccessConfirmed: KeyboardBridge().fullAccessSeenAt != nil)
    }
}

/// Experiments › Key colors: the colour the full keyboard's keys take while it's on.
private struct KeyboardThemeRow: View {
    @Binding var theme: KeyboardTheme

    var body: some View {
        HStack(spacing: 12) {
            SettingsRowLabel(title: String(localized: "Color"))
            Spacer(minLength: 8)
            Menu {
                ForEach(KeyboardTheme.allCases, id: \.self) { option in
                    Button {
                        theme = option
                    } label: {
                        if theme == option {
                            Label(option.name, systemImage: "checkmark")
                        } else {
                            Text(option.name)
                        }
                    }
                }
            } label: {
                SettingsMenuValue(value: theme.name)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }
}
