import CoreGraphics
import XCTest
@testable import HEX

/// The line maths of Jex's space bar (`SpaceCursorLines`) and its up-and-down grid
/// (`SpaceCursor`): lines the text breaks are exact, wrapped rows are `rowLength` characters.
final class SpaceCursorLinesTests: XCTestCase {
    private typealias Lines = SpaceCursorLines

    private func step(_ direction: Int, goal: Int, _ phase: Lines.Phase = .begin, before: String, after: String, row: Int = 40) -> Lines.Step? {
        Lines.step(Lines.Move(direction: direction, goal: goal, phase: phase), before: before, after: after, rowLength: row)
    }

    /// Applies one line move to `text` with the cursor at `index` (characters), with the whole
    /// text as context, as a host that shows it all: the index it lands on.
    private func apply(_ direction: Int, goal: Int, in text: String, at index: Int, row: Int = 40) -> Int {
        var at = index
        var move = Lines.Move(direction: direction, goal: goal)
        for _ in 0..<6 {
            let chars = Array(text)
            guard let s = Lines.step(move, before: String(chars[..<at]), after: String(chars[at...]), rowLength: row) else { return at }
            let target = at + s.units
            if target < 0 || target > chars.count { return at }
            at = target
            guard let next = s.next else { return at }
            move.phase = next
        }
        return at
    }

    func testAColumnIsTheCharactersPlaceInItsRow() {
        XCTAssertEqual(Lines.column(before: "one\ntwo th", after: "ree\nfour", rowLength: 40), 6)
        XCTAssertEqual(Lines.column(before: String(repeating: "a", count: 45), after: "bc", rowLength: 40), 5)
        XCTAssertEqual(Lines.column(before: String(repeating: "a", count: 40), after: "", rowLength: 40), 40, "the end of a full row stays on it")
    }

    func testUpAndDownAShownLineKeepTheColumn() {
        let text = "first line here\nsecond line\nthird line is longest"
        // In "third line is longest" at 9: "third lin|e".
        let start = 28 + 9
        let up = apply(-1, goal: 9, in: text, at: start)
        XCTAssertEqual(up, 16 + 9, "second line, column 9")
        XCTAssertEqual(apply(-1, goal: 9, in: text, at: up), 9, "first line, column 9")
        XCTAssertEqual(apply(1, goal: 9, in: text, at: 9), 25)
        XCTAssertEqual(apply(1, goal: 9, in: text, at: 25), start, "and back down to the same character")
    }

    func testAShorterLineClampsAndTheGoalHolds() {
        let text = "a long first line of text\nshort\nanother long line of text"
        let start = 32 + 20
        let up = apply(-1, goal: 20, in: text, at: start)
        XCTAssertEqual(up, 26 + 5, "clamped to the end of \"short\"")
        XCTAssertEqual(apply(-1, goal: 20, in: text, at: up), 20, "the goal is still 20")
        XCTAssertEqual(apply(1, goal: 20, in: text, at: up), start)
    }

    func testAWrappedParagraphMovesARowOfCharacters() {
        let paragraph = String(repeating: "word ", count: 30) // 150 characters, rows of 40
        XCTAssertEqual(apply(-1, goal: 13, in: paragraph, at: 93), 53)
        XCTAssertEqual(apply(1, goal: 13, in: paragraph, at: 53), 93)
        XCTAssertEqual(apply(1, goal: 13, in: paragraph, at: 93), 133)
        XCTAssertEqual(apply(1, goal: 13, in: paragraph, at: 133), 150, "the last row, nothing below: the end")
    }

    func testFromAWrappedParagraphsFirstRowToTheLastRowOfTheOneAbove() {
        let above = String(repeating: "x", count: 95) // rows 0-39, 40-79, 80-95
        let text = above + "\n" + "below it"
        XCTAssertEqual(apply(-1, goal: 6, in: text, at: 96 + 6), 86, "last row of the paragraph above, column 6")
        XCTAssertEqual(apply(-1, goal: 30, in: text, at: 96 + 6), 95, "past its end: clamped")
        XCTAssertEqual(apply(1, goal: 6, in: text, at: 86), 96 + 6)
    }

    func testTheFirstAndLastLinesGoToTheTextsEdges() {
        let text = "one two\nthree four"
        XCTAssertEqual(apply(-1, goal: 4, in: text, at: 4), 0, "up from the first line: the start")
        XCTAssertEqual(apply(1, goal: 4, in: text, at: 12), 18, "down from the last line: the end")
    }

    func testWithOnlyTheParagraphShownALineGoesInSteps() {
        // A host that stops its context at line breaks: in "second" at 3, the line above
        // "first line" can't be seen.
        let toEdge = step(-1, goal: 3, before: "sec", after: "ond")
        XCTAssertEqual(toEdge, Lines.Step(units: -3, next: .toEdge))
        let over = step(-1, goal: 3, .toEdge, before: "", after: "second")
        XCTAssertEqual(over, Lines.Step(units: -1, next: .settle, probe: true))
        XCTAssertEqual(step(-1, goal: 3, .settle, before: "first line", after: ""), Lines.Step(units: -7, next: nil))
        // Down the same way.
        XCTAssertEqual(step(1, goal: 3, before: "fir", after: "st line"), Lines.Step(units: 7, next: .toEdge))
        XCTAssertEqual(step(1, goal: 3, .toEdge, before: "first line", after: ""), Lines.Step(units: 1, next: .settle, probe: true))
        XCTAssertEqual(step(1, goal: 3, .settle, before: "", after: "second"), Lines.Step(units: 3, next: nil))
        XCTAssertNil(step(1, goal: 0, .settle, before: "", after: "second"), "column 0: there already")
    }

    func testStepsAreInTheHostsUnits() {
        // 👍🏽 is one character, four UTF-16 units.
        XCTAssertEqual(step(-1, goal: 2, before: "a👍🏽b\nc👍🏽", after: ""), Lines.Step(units: -(5 + 1 + 1), next: nil))
        XCTAssertEqual(step(1, goal: 2, before: "a👍🏽", after: "b\nc👍🏽d"), Lines.Step(units: 1 + 1 + 5, next: nil))
    }

    func testTheGridHasADeadZoneAndHysteresis() {
        XCTAssertEqual(SpaceCursor.lines(for: -15, from: 0), 0)
        XCTAssertEqual(SpaceCursor.lines(for: -19, from: 0), 0, "past the dead zone by less than the hysteresis")
        XCTAssertEqual(SpaceCursor.lines(for: -21, from: 0), -1)
        XCTAssertEqual(SpaceCursor.lines(for: -17, from: -1), -1, "back inside, but not by the hysteresis")
        XCTAssertEqual(SpaceCursor.lines(for: -11, from: -1), 0)
        XCTAssertEqual(SpaceCursor.lines(for: -16 - 18 - 5, from: -1), -2)
        XCTAssertEqual(SpaceCursor.lines(for: 16 + 18 * 3 + 5, from: 0), 4)
    }

    func testAWobbleAlongNeverChangesTheLine() {
        // 100 pt right in a second at 120 Hz, wobbling ±8 pt three times and drifting 25 pt.
        var cursor = SpaceCursor(x: 0, y: 0, time: 0)
        for i in 1...120 {
            let t = Double(i) / 120
            cursor.move(to: CGPoint(x: 100 * t, y: 8 * sin(t * 6 * .pi) + 25 * t), at: t)
        }
        XCTAssertEqual(cursor.axis, .along)
        XCTAssertEqual(cursor.pendingLines, 0)
        XCTAssertEqual(cursor.pending, 13)
    }

    func testADragUpWithADriftKeepsTheColumn() {
        // 60 pt up in half a second, drifting 12 pt right.
        var cursor = SpaceCursor(x: 0, y: 0, time: 0)
        for i in 1...60 {
            let t = Double(i) / 120
            cursor.move(to: CGPoint(x: 24 * t, y: -120 * t), at: t)
        }
        XCTAssertEqual(cursor.axis, .upDown)
        XCTAssertEqual(cursor.pending, 0, "the drift moved nothing along")
        XCTAssertEqual(cursor.pendingLines, -3)
        // And back down where it began: no lines.
        for i in 1...60 {
            let t = 0.5 + Double(i) / 120
            cursor.move(to: CGPoint(x: 12, y: -60 + 120 * (t - 0.5)), at: t)
        }
        XCTAssertEqual(cursor.pendingLines, 0)
    }

    func testLinesGoOneAtATimeAndAnIgnoredStepIsTheTextsStart() {
        var cursor = SpaceCursor(x: 0, y: 0, time: 0)
        for i in 1...24 { cursor.move(to: CGPoint(x: 0, y: -2 * CGFloat(i)), at: Double(i) / 120) }
        XCTAssertEqual(cursor.pendingLines, -2)
        // A host showing one paragraph: "ab|cd" with "first" above it.
        XCTAssertEqual(cursor.takeMove(at: 1, before: "ab", after: "cd"), -2, "to the paragraph's start")
        XCTAssertNil(cursor.takeMove(at: 1.01, before: "ab", after: "cd"), "one in flight")
        cursor.hostChanged(before: "", after: "abcd")
        XCTAssertEqual(cursor.takeMove(at: 1.02, before: "", after: "abcd"), -1, "over the line break")
        cursor.hostChanged(before: "first", after: "")
        XCTAssertEqual(cursor.takeMove(at: 1.03, before: "first", after: ""), -3, "into column 2")
        cursor.hostChanged(before: "fi", after: "rst")
        XCTAssertEqual(cursor.takeMove(at: 1.04, before: "fi", after: "rst"), -2, "the second line: to the start")
        cursor.hostChanged(before: "", after: "first")
        XCTAssertEqual(cursor.takeMove(at: 1.05, before: "", after: "first"), -1, "a step past it")
        // No answer: the host ignored it at the text's start.
        XCTAssertNil(cursor.takeMove(at: 1.2, before: "", after: "first"))
        XCTAssertEqual(cursor.pendingLines, 0)
        XCTAssertFalse(cursor.hasWork)
        XCTAssertEqual(cursor.sentUnits, -8, "-2, -1, -3, -2 and the ignored -1 taken back")
        // More travel up does nothing; coming back down moves at once.
        for i in 1...20 { cursor.move(to: CGPoint(x: 0, y: -48 - 2 * CGFloat(i)), at: 2 + Double(i) / 120) }
        XCTAssertNil(cursor.takeMove(at: 3, before: "", after: "first"))
        for i in 1...6 { cursor.move(to: CGPoint(x: 0, y: -88 + 4 * CGFloat(i)), at: 3 + Double(i) / 120) }
        XCTAssertEqual(cursor.pendingLines, 1)
    }
}
