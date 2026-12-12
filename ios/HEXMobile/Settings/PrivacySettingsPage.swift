import SwiftUI

extension AstraDictation {
    static let workDisclosure = String(localized: "Jex can send up to 60 seconds of audio. Each OpenAI call includes your relay’s work profile, even before Stop if you use phrase transcription. Jex may indicate a message, search or post. App names and surrounding text stay private. Your proxy may keep audio, text and profile details. Incognito stays on this iPhone.")

    var streamDisclosure: String {
        let limit = usesWorkContext ? 60 : 30
        return String(localized: "Your server receives up to \(limit) seconds as you speak, even if you cancel. Only finished recordings go to OpenAI. Your proxy may keep audio or text. Incognito stays on this iPhone.")
    }

    var phraseDisclosure: String {
        let limit = usesWorkContext ? 60 : 30
        return String(localized: "Your server can send phrases to OpenAI before you stop, even if you cancel or go over \(limit) seconds. Each recording can use up to three calls. Your proxy may keep audio or text. Incognito stays on this iPhone.")
    }
}

/// Settings › Privacy: what Hex keeps about how you type, all of it on this iPhone, and
/// under Advanced the typing logs you can record to export.
struct PrivacySettingsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var learnTyping = TypingJournalSettings().isEnabled
    @State private var typingLogs = TypingLogSettings().isEnabled
    @State private var showTypingLogs = false
    @State private var confirmingTypingLogs = SettingsSnapshotFixture.confirmsTypingLogs

    private var astraPrivacy: String {
        let lab = AstraDictation()
        if lab.transcribesPhrases { return lab.phraseDisclosure }
        if lab.streamsAudio { return lab.streamDisclosure }
        return lab.isEnabled
            ? String(localized: "On in Labs. Short dictations, including auto-start and shortcuts, go through your private server to OpenAI. Incognito stays on this iPhone.")
            : String(localized: "Off in Labs. Dictation stays on this iPhone.")
    }

    var body: some View {
        SettingsPageScaffold(title: "Privacy") {
            HStack(spacing: 7) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.medium))
                Text("Typing data stays on this iPhone")
                    .font(.subheadline)
            }
            .foregroundStyle(HexTheme.textMuted)
            .padding(.horizontal, 16)
            .padding(.bottom, 2)

            SettingsCard {
                // Not only for the full keyboard: it also learns from dictations the
                // dictation bar inserts. On until turned off (`TypingJournalSettings`).
                SettingsToggleRow(
                    title: String(localized: "Learn how I type"),
                    detail: String(localized: "Learns on this iPhone from your taps and the words you use and fix in Jex"),
                    isOn: $learnTyping
                )

                if learnTyping {
                    SettingsDivider()
                    TypingInsightsView()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
            }

            SettingsSectionHeader(title: "Advanced")

            SettingsCard {
                // Apart from Learn how I type: this keeps everything, to export and train on.
                // Turning it on asks first (App Review 2.5.14); turning it off doesn't.
                SettingsToggleRow(
                    title: String(localized: "Record typing logs"),
                    detail: String(localized: "Keeps 14 days of taps and typed text on this iPhone, to export"),
                    isOn: Binding(
                        get: { typingLogs },
                        set: { on in
                            if on {
                                confirmingTypingLogs = true
                            } else {
                                typingLogs = false
                            }
                        }
                    )
                )
                .alert("Record typing logs?", isPresented: $confirmingTypingLogs) {
                    Button("Cancel", role: .cancel) {}
                    Button("Turn On") {
                        typingLogs = true
                    }
                } message: {
                    Text("The Jex keyboard will record each tap and the text you type or dictate, including text around the cursor, for 14 days. Logs stay on this iPhone. Password, code and card fields are never recorded.")
                }

                if typingLogs {
                    SettingsDivider()
                    Button {
                        showTypingLogs = true
                    } label: {
                        SettingsLinkLabel(title: String(localized: "Typing logs"))
                    }
                    .buttonStyle(.plain)
                }
            }

            if AstraDictation.endpoint != nil {
                SettingsSectionHeader(title: "Astra dictation")
                if AstraDictation().usesWorkContext {
                    Text(AstraDictation.workDisclosure)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                }
                if AstraDictation().isEnabled {
                    Text(AstraDiagnosticsView.disclosure)
                        .font(.footnote)
                        .foregroundStyle(HexTheme.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                }
                Text(astraPrivacy)
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
            }

            // What Send feedback sends, and when (FeedbackForm; the website's policy says the same).
            if Feedback.isAvailable {
                SettingsSectionHeader(title: "Feedback")
                Text("Feedback is sent only when you tap Send. It excludes dictations, typing and learned words.")
                    .font(.footnote)
                    .foregroundStyle(HexTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
            }

            // The one request Hex makes by itself, said as Android's Privacy page says its
            // update check: the model downloads (Parakeet's files, from Hugging Face).
            Text("Jex downloads its own speech models from Hugging Face; that request carries nothing about you or what you say, though Hugging Face sees your internet address, as with any website.")
                .font(.footnote)
                .foregroundStyle(HexTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
        }
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: learnTyping)
        .animation(HexMotion.settleAnimation(reduceMotion: reduceMotion), value: typingLogs)
        .sheet(isPresented: $showTypingLogs) {
            TypingLogsView()
        }
        .onChange(of: learnTyping) { _, enabled in
            TypingJournalSettings().isEnabled = enabled
        }
        .onChange(of: typingLogs) { _, enabled in
            TypingLogSettings().isEnabled = enabled
        }
        .onAppear {
            learnTyping = TypingJournalSettings().isEnabled
            typingLogs = TypingLogSettings().isEnabled
        }
    }
}
