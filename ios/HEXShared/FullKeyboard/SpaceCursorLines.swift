import Foundation

/// Up and down for Jex's space-bar cursor (`SpaceCursor`), from the host's context alone. A
/// keyboard sees the text around the cursor and can move it by an offset; it never sees where the
/// host wraps a long paragraph onto its next row.
///
/// - Lines the text breaks (`\n`) are exact: a line up or down keeps the column (the character's
///   place in its line), clamped to the shorter line, as a text editor does.
/// - Rows the host wraps a long paragraph into can't be seen, so a paragraph counts as rows of
///   `rowLength` characters: a line up inside one is `rowLength` characters back. It lands about
///   above, a few characters off when the field is narrower or wider than the guess, and up then
///   down comes back to the same character because both are the same count.
/// - The column the first line move started from (`Move.goal`) holds for the whole drag up and
///   down, so passing a short line doesn't lose it.
/// - Where the host shares only the cursor's paragraph, a line goes in steps, each from the
///   context the host shows after the last one landed: to the paragraph's edge, over the line
///   break (`Step.probe`: past the text's start or end the host ignores it), then into the column
///   (`Phase.settle`).
nonisolated enum SpaceCursorLines {
    enum Phase: Equatable {
        /// From where the cursor is.
        case begin
        /// Going to the paragraph's edge, to cross to the next.
        case toEdge
        /// Just over the line break, at the end of the line above or the start of the one below.
        case settle
    }

    struct Move: Equatable {
        /// -1 up, 1 down.
        var direction: Int
        /// The column to land on, within a row of `rowLength`.
        var goal: Int
        var phase: Phase = .begin
    }

    struct Step: Equatable {
        /// UTF-16 units to move the host's cursor by.
        var units: Int
        /// What comes once it lands, or nil: the line is done.
        var next: Phase?
        /// A step over a line break the context doesn't show: at the text's start or end the
        /// host ignores it.
        var probe = false
    }

    /// The paragraph around the cursor as the context shows it.
    struct Paragraph {
        /// The paragraph's text before and after the cursor.
        var head: [Character]
        var tail: [Character]
        /// The context's text before `head`, ending with the line break, if it shows one.
        var above: [Character]?
        /// The context's text after `tail`, starting with the line break, if it shows one.
        var below: [Character]?

        init(before: String, after: String) {
            let b = Array(before), a = Array(after)
            if let i = b.lastIndex(where: \.isNewline) {
                head = Array(b[(i + 1)...])
                above = Array(b[...i])
            } else {
                head = b
            }
            if let i = a.firstIndex(where: \.isNewline) {
                tail = Array(a[..<i])
                below = Array(a[i...])
            } else {
                tail = a
            }
        }

        var index: Int { head.count }
        var length: Int { head.count + tail.count }
    }

    /// The row the cursor at `index` is on, in a paragraph of `length`: the end of a paragraph
    /// that fills its last row stays on it.
    static func row(of index: Int, length: Int, rowLength: Int) -> Int {
        guard length > 0 else { return 0 }
        return min(index / rowLength, (length - 1) / rowLength)
    }

    /// The column the cursor is in now: what a line move from here keeps.
    static func column(before: String, after: String, rowLength: Int) -> Int {
        let paragraph = Paragraph(before: before, after: after)
        let r = row(of: paragraph.index, length: paragraph.length, rowLength: rowLength)
        return paragraph.index - r * rowLength
    }

    /// The next step of `move` from the host's context now, or nil: the cursor is there.
    static func step(_ move: Move, before: String, after: String, rowLength: Int) -> Step? {
        let paragraph = Paragraph(before: before, after: after)
        switch (move.direction < 0, move.phase) {
        case (true, .begin): return upBegin(paragraph, goal: move.goal, rowLength: rowLength)
        case (true, .toEdge): return upToEdge(paragraph, goal: move.goal, rowLength: rowLength)
        case (true, .settle): return upSettle(paragraph, goal: move.goal, rowLength: rowLength)
        case (false, .begin): return downBegin(paragraph, goal: move.goal, rowLength: rowLength)
        case (false, .toEdge): return downToEdge(paragraph, goal: move.goal)
        case (false, .settle): return downSettle(paragraph, goal: move.goal)
        }
    }

    // MARK: - Up

    private static func upBegin(_ p: Paragraph, goal: Int, rowLength: Int) -> Step? {
        let r = row(of: p.index, length: p.length, rowLength: rowLength)
        guard r > 0 else { return upToEdge(p, goal: goal, rowLength: rowLength) }
        let target = min((r - 1) * rowLength + goal, p.index)
        return Step(units: -units(p.head[target...]), next: nil)
    }

    private static func upToEdge(_ p: Paragraph, goal: Int, rowLength: Int) -> Step? {
        if let above = p.above, let lineBreak = above.last {
            // The line above shows: straight to its column.
            let previous = Array(above.dropLast())
            let start = (previous.lastIndex(where: \.isNewline)).map { $0 + 1 } ?? 0
            let line = Array(previous[start...])
            let target = landing(inLineOf: line.count, goal: goal, rowLength: rowLength)
            return Step(units: -(units(p.head[...]) + lineBreak.utf16.count + units(line[target...])), next: nil)
        }
        if !p.head.isEmpty { return Step(units: -units(p.head[...]), next: .toEdge) }
        return Step(units: -1, next: .settle, probe: true)
    }

    private static func upSettle(_ p: Paragraph, goal: Int, rowLength: Int) -> Step? {
        let target = min(row(of: p.index, length: p.length, rowLength: rowLength) * rowLength + goal, p.index)
        guard target < p.index else { return nil }
        return Step(units: -units(p.head[target...]), next: nil)
    }

    /// Where the column `goal` is on the last row of a line `length` long.
    private static func landing(inLineOf length: Int, goal: Int, rowLength: Int) -> Int {
        min(row(of: length, length: length, rowLength: rowLength) * rowLength + goal, length)
    }

    // MARK: - Down

    private static func downBegin(_ p: Paragraph, goal: Int, rowLength: Int) -> Step? {
        let r = row(of: p.index, length: p.length, rowLength: rowLength)
        let last = row(of: p.length, length: p.length, rowLength: rowLength)
        guard r < last else { return downToEdge(p, goal: goal) }
        let target = min((r + 1) * rowLength + goal, p.length)
        return Step(units: units(p.tail[..<(target - p.index)]), next: nil)
    }

    private static func downToEdge(_ p: Paragraph, goal: Int) -> Step? {
        if let below = p.below, let lineBreak = below.first {
            let next = Array(below.dropFirst())
            let line = next.prefix(while: { !$0.isNewline })
            return Step(units: units(p.tail[...]) + lineBreak.utf16.count + units(line.prefix(goal)), next: nil)
        }
        if !p.tail.isEmpty { return Step(units: units(p.tail[...]), next: .toEdge) }
        return Step(units: 1, next: .settle, probe: true)
    }

    private static func downSettle(_ p: Paragraph, goal: Int) -> Step? {
        let target = min(goal, p.tail.count)
        guard target > 0 else { return nil }
        return Step(units: units(p.tail[..<target]), next: nil)
    }

    private static func units<C: Collection>(_ characters: C) -> Int where C.Element == Character {
        characters.reduce(0) { $0 + $1.utf16.count }
    }
}
