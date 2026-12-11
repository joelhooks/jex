import Foundation

/// Labs › Don't suggest words (`SuggestionBlockList`): words you held in the strip and chose
/// Don't suggest for. `blockedSuggestions` keeps them out of `mayOffer`, the strip worker's
/// search, the decoders' `NeverSuggest`, your own words' lists and what space puts in
/// (`cautiousReplacement`), whatever your own words say; your text replacements still apply,
/// and a blocked word you type in full stays as typed (`ownReplacement`).
@MainActor
extension AutocorrectEngine {
    /// Every word the decoders never offer: the offensive words the setting blocks, and the
    /// ones you chose Don't suggest for.
    var neverOffered: [String] {
        offensiveWords.blocked(allowSwearing: allowsSwearing) + blockedSuggestions.sorted
    }
}
