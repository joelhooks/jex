import UIKit

/// Labs › Don't suggest words: hold a word the strip suggested (a completion, a correction, a
/// next word or a swipe's other reading) and the strip offers Don't suggest; its chip keeps the
/// word out of the strip, autocorrect, swipes and repairs (`SuggestionBlockList`). What you
/// typed keeps its hold (Add to vocabulary, which takes a word back off the list), and Labs
/// lists the words to take back. Never offered in a password, email, URL or code field, nor
/// while the Lab is off; with Incognito on, or without Full Access, nothing is saved and the
/// word is blocked only while this keyboard runs.
@MainActor
extension FullKeyboardView {
    /// Suggestions Don't suggest can take: words the keyboard offered, never yours.
    static func offersSuggestionBlock(for kind: KeyboardSuggestion.Kind) -> Bool {
        switch kind {
        case .primary, .secondary, .nextWord, .swiped: true
        case .keepLiteral, .emoji, .revert: false
        }
    }

    /// Whether Don't suggest saves to the App Group: not while Incognito is on, and not
    /// without Full Access, where the keyboard can't write there.
    var savesSuggestionBlocks: Bool {
        !engine.incognito && model.hasFullAccess
    }

    func offerSuggestionBlock(_ suggestion: KeyboardSuggestion) {
        let word = suggestion.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard suggestionBlocksEnabled, Self.offersSuggestionBlock(for: suggestion.kind),
              !engine.needsLiteralText, engine.field.takesWords, !word.isEmpty,
              word.count <= SuggestionBlockSettings.maxWordLength,
              !engine.autocorrect.blockedSuggestions.blocks(word) else { return }
        typingLog?.ui("suggestion_block_offer")
        selectionFeedback()
        vocabularyOffer = nil
        suggestionBlockOffer = word
        refreshStrip()
    }

    var suggestionBlockNotice: KeyboardStripNotice? {
        guard let word = suggestionBlockOffer else { return nil }
        let detail = if savesSuggestionBlocks {
            String(localized: "Never suggested again")
        } else if engine.incognito {
            String(localized: "Not saved while Incognito is on")
        } else {
            String(localized: "Not saved without Full Access")
        }
        return KeyboardStripNotice(title: "“\(word)”", detail: detail, button: String(localized: "Don't suggest"))
    }

    /// Blocks `word` at once, and saves it unless `savesSuggestionBlocks` says not to.
    func blockSuggestion(_ word: String) {
        guard suggestionBlocksEnabled, suggestionBlockOffer == word,
              !engine.needsLiteralText, engine.field.takesWords else {
            suggestionBlockOffer = nil
            refreshStrip()
            return
        }
        typingLog?.ui("suggestion_block")
        if savesSuggestionBlocks {
            suggestionBlockSettings.block(word)
        } else {
            sessionSuggestionBlocks = SuggestionBlockSettings.sanitize(sessionSuggestionBlocks + [word])
        }
        suggestionBlockOffer = nil
        applySuggestionBlocks(SuggestionBlockList(suggestionBlockSettings.words + sessionSuggestionBlocks))
    }

    /// Takes `word` off the list, if it is on it (Add to vocabulary). Incognito writes nothing.
    func unblockSuggestion(_ word: String) {
        guard engine.autocorrect.blockedSuggestions.blocks(word) else { return }
        let key = SuggestionBlockList.key(word)
        sessionSuggestionBlocks.removeAll { $0 == key }
        if savesSuggestionBlocks { suggestionBlockSettings.unblock(word) }
        applySuggestionBlocks(engine.autocorrect.blockedSuggestions.removing(word))
    }

    /// Reads the Lab and its words once per settings sync, never per keystroke: off, nothing
    /// is read past the switch and nothing is blocked.
    func syncSuggestionBlocks() {
        let settings = suggestionBlockSettings
        suggestionBlocksEnabled = settings.isEnabled
        if !suggestionBlocksEnabled { suggestionBlockOffer = nil }
        let list = suggestionBlocksEnabled ? SuggestionBlockList(settings.words + sessionSuggestionBlocks) : SuggestionBlockList()
        guard engine.autocorrect.blockedSuggestions != list else { return }
        engine.autocorrect.blockedSuggestions = list
        engine.refreshSuggestions()
    }

    private func applySuggestionBlocks(_ list: SuggestionBlockList) {
        engine.autocorrect.blockedSuggestions = list
        // Any search still running publishes through the same filter (`publishSuggestions`).
        engine.refreshSuggestions()
        plane.swipe?.syncWords()
        refreshStrip()
    }
}
