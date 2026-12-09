import CoreGraphics

/// Jex: Gboard's key hints on an iPhone's letters. Each letter key carries a small grey
/// character in its top-right corner, and holding the key offers it first in the long-press
/// callout, under the finger: let go in place and it goes in as a typed character (a mark after
/// a word corrects it, as a flick does). Gboard's English rows (iOS, read off a screenshot,
/// 2026-12-05): 1 to 0 over row 1, @ # $ % & - ( ) : over row 2, " ' , . ! ? / over row 3.
///
/// English on QWERTY only, the rows Gboard's hints were read on; other languages and layouts keep
/// Apple's long presses. With Settings › Keyboard › Number row on, row 1 keeps none: the digits
/// have their own keys. The docked iPad keeps Apple's key flicks (`KeyboardFlicks`) instead.
nonisolated enum KeyboardHints {
    /// On in Jex. The engine tests that pin Apple's own long presses and blank space bar turn it
    /// off; the typing gate keeps it on, as it ships.
    nonisolated(unsafe) static var isEnabled = true

    private static let digits = "1234567890".map(String.init)
    private static let middle = ["@", "#", "$", "%", "&", "-", "(", ")", ":"]
    private static let bottom = ["\"", "'", ",", ".", "!", "?", "/"]

    private static let qwerty = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]

    static func add(to keys: inout [KeyboardKey], layer: KeyboardLayer, language: KeyboardLanguage, numberRow: Bool) {
        guard isEnabled, layer == .letters, language == .english else { return }
        let rows: [[String]] = [numberRow ? [] : digits, middle, bottom]
        for row in 0..<3 where !rows[row].isEmpty {
            let letters = keys.indices.filter { keys[$0].row == row && keys[$0].shifted == nil && keys[$0].character?.first?.isLetter == true }
            // By letter, not position: the Duo's split keyboard repeats G and V on both halves,
            // and each copy gets its hint.
            guard Set(letters.compactMap { keys[$0].character }) == Set(qwerty[row].map(String.init)) else { continue }
            let hints = Dictionary(uniqueKeysWithValues: zip(qwerty[row].map(String.init), rows[row]))
            for i in letters {
                keys[i].hint = keys[i].character.flatMap { hints[$0] }
            }
        }
    }
}
