import Foundation

/// Settings › Labs › Don't suggest words: hold a suggested word in the strip and Don't suggest
/// keeps it out of the strip, autocorrect, swipe readings and repairs from then on. The words
/// are kept, lowercased, in the App Group, and Labs lists them to take back. Off by default;
/// off, the saved words are kept but nothing reads them.
nonisolated struct SuggestionBlockSettings {
    static let maxWordCount = 500
    static let maxWordLength = 64

    private enum Key {
        static let enabled = "experiments.suggestionBlocks"
        static let words = "suggestionBlocks.words"
    }

    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults) {
        self.defaults = defaults
    }

    var isEnabled: Bool {
        get { defaults?.bool(forKey: Key.enabled) ?? false }
        nonmutating set { defaults?.set(newValue, forKey: Key.enabled) }
    }

    /// The saved words, newest last, always sanitized.
    var words: [String] {
        get { Self.sanitize(defaults?.stringArray(forKey: Key.words) ?? []) }
        nonmutating set { defaults?.set(Self.sanitize(newValue), forKey: Key.words) }
    }

    /// What the keyboard applies: the saved words while the Lab is on, else none.
    var active: SuggestionBlockList {
        isEnabled ? SuggestionBlockList(words) : SuggestionBlockList()
    }

    func block(_ word: String) {
        words = words + [word]
    }

    func unblock(_ word: String) {
        let key = SuggestionBlockList.key(word)
        words = words.filter { $0 != key }
    }

    /// Lowercased and trimmed, blanks, duplicates and over-long words dropped, at most
    /// `maxWordCount`, the oldest going first.
    static func sanitize(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for word in raw.reversed() {
            let key = SuggestionBlockList.key(word)
            guard !key.isEmpty, key.count <= maxWordLength, seen.insert(key).inserted else { continue }
            result.append(key)
            if result.count == maxWordCount { break }
        }
        return result.reversed()
    }
}

/// The words never to offer, as the keyboard holds them in memory: read once per settings sync,
/// so a suggestion's check is one set lookup, never the disk.
nonisolated struct SuggestionBlockList: Equatable, Sendable {
    private(set) var words: Set<String> = []

    init() {}

    init(_ words: some Sequence<String>) {
        self.words = Set(words.map(Self.key).filter { !$0.isEmpty })
    }

    var isEmpty: Bool { words.isEmpty }

    static func key(_ word: String) -> String {
        word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether `candidate`, or one of the words it is spelled with ("up to"), was blocked,
    /// whatever its capitals.
    func blocks(_ candidate: String) -> Bool {
        guard !words.isEmpty else { return false }
        let key = Self.key(candidate)
        if words.contains(key) { return true }
        guard key.contains(" ") || key.contains("-") else { return false }
        return key.split(whereSeparator: { $0 == " " || $0 == "-" }).contains { words.contains(String($0)) }
    }

    /// The suggestions the strip may show: every blocked word taken out, except what you typed
    /// (`keepLiteral`) and what autocorrect changed (`revert`), which are yours, never offers.
    func filtered(_ suggestions: [KeyboardSuggestion]) -> [KeyboardSuggestion] {
        guard !words.isEmpty else { return suggestions }
        return suggestions.filter { $0.kind == .keepLiteral || $0.kind == .revert || $0.kind == .emoji || !blocks($0.replacement) }
    }

    func adding(_ word: String) -> SuggestionBlockList {
        var copy = self
        let key = Self.key(word)
        if !key.isEmpty { copy.words.insert(key) }
        return copy
    }

    func removing(_ word: String) -> SuggestionBlockList {
        var copy = self
        copy.words.remove(Self.key(word))
        return copy
    }

    /// The words as `TypingDecoder.NeverSuggest` reads them.
    var sorted: [String] { words.sorted() }
}
