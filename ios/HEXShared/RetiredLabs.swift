import Foundation

/// Settings › Labs, pruned for Jex so only the actively used switches remain. Every other switch
/// keeps its key, so existing settings carry over unchanged.
///
/// Retired switches leave Settings, and once per App Group their stored value is cleared, so each
/// reads its default from then on: off for the ones Jex drops, on for the ones it promotes. Their
/// code stays (upstream Hex still merges into it), but nothing in Settings turns them on again.
nonisolated enum RetiredLabs {
    /// Set once `applyOnce(to:)` has run; a later pruning clears under a new key.
    static let appliedKey = "migrations.retiredLabs.v1"

    /// Dropped: off for good.
    static let pinnedOff: [String] = [
        "experiments.trackpad2D",                  // 2D trackpad: up and down is the default now
        "experiments.trackpadHaptics",             // ticks for the 2D trackpad and two-thumb ends
        "experiments.swipeDeleteLetterByLetter",   // Delete takes a swiped word back whole
        "experiments.hideWordSuggestions",         // the strip suggests; the LSTM drives it
        "experiments.swipeMoreLanguages",          // English swipes either way
        "experiments.germanSpatialAutocorrect",
        KoreanKeyboardExperiment.key,
        "experiments.quickAccents",
        "experiments.dvorakPunctuation",
        HinglishSettings.enabledKey,
        GreeklishSettings.enabledKey,
        TwoLanguageDictationSettings.enabledKey,
        "experiments.learnPerLanguage",            // TypingJournalSettings.learnsPerLanguage
        "experiments.emojiLettersUnderEmojiKey",   // ABC under the emoji key: off since Dec 9, the bar's spacing
    ]

    /// Promoted: on for everyone, with no switch. Each one's default is already on.
    static let promoted: [String] = [
        "experiments.spatialAutocorrect",          // Settings › Keyboard's "Spatial autocorrect"
        "settings.keyboardAnimateSuggestions",     // Reduce Motion still fades them
    ]

    /// Once per App Group: clears every retired switch. The app and the keyboard both call it,
    /// whichever runs first after the update; without the App Group there's nothing stored.
    static func applyOnce(to defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        guard let defaults, !defaults.bool(forKey: appliedKey) else { return }
        for key in pinnedOff + promoted {
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: appliedKey)
    }
}
