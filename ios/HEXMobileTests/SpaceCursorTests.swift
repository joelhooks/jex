import UIKit
import XCTest
@testable import HEX

/// Jex's space-bar cursor (`SpaceCursor`): a character per 8 pt along, a light gain, and one
/// move to the host at a time.
final class SpaceCursorTests: XCTestCase {
    func testACharacterPerEightPointsOnAGridFromTheHold() {
        var cursor = SpaceCursor(x: 100, time: 0)
        cursor.move(toX: 97, at: 1)
        XCTAssertEqual(cursor.pending, 0, "under half a character: nothing")
        cursor.move(toX: 95.9, at: 2)
        XCTAssertEqual(cursor.pending, -1, "past half a character: one back")
        cursor.move(toX: 79.9, at: 3)
        XCTAssertEqual(cursor.pending, -3, "20.1 pt back: steps at 4, 12 and 20 pt")
        cursor.move(toX: 100, at: 4)
        XCTAssertEqual(cursor.pending, 0, "back where it began: the same character")
        cursor.move(toX: 115, at: 5)
        XCTAssertEqual(cursor.pending, 2, "and on the other way")
    }

    /// Settings › Keyboard › Cursor speed scales the grid: at each speed a character per
    /// 8 pt times its scale, and back the same distance is the same character.
    func testTheGridReturnsAtEveryCursorSpeed() {
        XCTAssertEqual(SpaceCursorSpeed.allCases.map(\.scale), [1.5, 1, 0.7])
        for speed in SpaceCursorSpeed.allCases {
            let pitch = 8 * speed.scale
            var cursor = SpaceCursor(x: 100, time: 0, scale: speed.scale)
            XCTAssertEqual(cursor.characterPitch, pitch, accuracy: 0.001)
            XCTAssertEqual(cursor.linePitch, 18 * speed.scale, accuracy: 0.001)
            // Slow (1 pt a second): no gain, so the travel is the finger's.
            cursor.move(toX: 100 - pitch / 2 + 0.1, at: 1)
            XCTAssertEqual(cursor.pending, 0, "\(speed): under half a character")
            cursor.move(toX: 100 - pitch / 2 - 0.1, at: 2)
            XCTAssertEqual(cursor.pending, -1, "\(speed): past half a character")
            cursor.move(toX: 100 - 2.5 * pitch - 0.1, at: 3)
            XCTAssertEqual(cursor.pending, -3, "\(speed): three cells back")
            cursor.move(toX: 100 + 3.5 * pitch + 0.1, at: 4)
            XCTAssertEqual(cursor.pending, 4, "\(speed): four the other way")
            cursor.move(toX: 100, at: 5)
            XCTAssertEqual(cursor.pending, 0, "\(speed): back where it began, the same character")
        }
        // The same slow 40 pt slide goes 3 characters at Slow, 5 at Normal and 7 at Fast.
        let counts = SpaceCursorSpeed.allCases.map { speed -> Int in
            var cursor = SpaceCursor(x: 0, time: 0, scale: speed.scale)
            for i in 1...20 { cursor.move(toX: CGFloat(-2 * i), at: Double(i) / 120) }
            return cursor.pending
        }
        XCTAssertEqual(counts, [-3, -5, -7])
    }

    /// Lines scale with the speed past the same 16 pt dead zone, and a drag back returns to no
    /// lines at each.
    func testLinesScaleWithCursorSpeedButNotTheDeadZone() {
        for speed in SpaceCursorSpeed.allCases {
            let pitch = 18 * speed.scale
            XCTAssertEqual(SpaceCursor.lines(for: -15, from: 0, pitch: pitch), 0, "\(speed): inside the dead zone")
            XCTAssertEqual(SpaceCursor.lines(for: -(16 + 4.5), from: 0, pitch: pitch), -1, "\(speed): the first line at the same place")
            XCTAssertEqual(SpaceCursor.lines(for: -(16 + pitch + 4.5), from: -1, pitch: pitch), -2, "\(speed): a line per pitch after")
            XCTAssertEqual(SpaceCursor.lines(for: -(16 + pitch - 4.5), from: -2, pitch: pitch), -1)
            var cursor = SpaceCursor(x: 0, y: 0, time: 0, scale: speed.scale)
            for i in 1...30 { cursor.move(to: CGPoint(x: 0, y: -2 * CGFloat(i)), at: Double(i) / 120) }
            XCTAssertEqual(cursor.pendingLines, -SpaceCursor.lines(for: 60, from: 0, pitch: pitch), "\(speed)")
            for i in 1...30 { cursor.move(to: CGPoint(x: 0, y: -60 + 2 * CGFloat(i)), at: 0.25 + Double(i) / 120) }
            XCTAssertEqual(cursor.pendingLines, 0, "\(speed): back down where it began")
        }
    }

    func testTheGainIsLight() {
        XCTAssertEqual(SpaceCursor.gain(speed: 0), 1)
        XCTAssertEqual(SpaceCursor.gain(speed: 400), 1)
        XCTAssertEqual(SpaceCursor.gain(speed: 800), 1.5, accuracy: 0.001)
        XCTAssertEqual(SpaceCursor.gain(speed: 1200), 2)
        XCTAssertEqual(SpaceCursor.gain(speed: 10_000), 2)
        // A slow finger, 2 pt every 120th of a second (240 pt/s): 40 pt is 5 characters.
        var cursor = SpaceCursor(x: 0, time: 0)
        for i in 1...20 { cursor.move(toX: CGFloat(-2 * i), at: Double(i) / 120) }
        XCTAssertEqual(cursor.pending, -5)
        // A flick, 15 pt a frame (1,800 pt/s): 120 pt goes twice as far.
        var flick = SpaceCursor(x: 0, time: 0)
        for i in 1...8 { flick.move(toX: CGFloat(-15 * i), at: Double(i) / 120) }
        XCTAssertLessThan(flick.pending, -20)
        XCTAssertGreaterThanOrEqual(flick.pending, -30)
    }

    func testMovesWaitForTheHostsAnswerAndGoAsOne() {
        // Started a second ago and moved 8 pt each 30 ms (267 pt/s): no gain.
        var cursor = SpaceCursor(x: 0, time: -1)
        let text = "the quick brown fox"
        cursor.move(toX: -12.1, at: 0)
        XCTAssertEqual(cursor.takeMove(at: 0, before: text, after: ""), -2)
        cursor.move(toX: -20.1, at: 0.03)
        XCTAssertNil(cursor.takeMove(at: 0.03, before: text, after: ""), "one on its way: the next waits")
        cursor.move(toX: -28.1, at: 0.06)
        XCTAssertNil(cursor.takeMove(at: 0.06, before: text, after: ""), "and the one after")
        XCTAssertTrue(cursor.isWaiting(at: 0.06))
        cursor.hostChanged(before: "the quick brown f", after: "ox")
        XCTAssertEqual(cursor.takeMove(at: 0.065, before: "the quick brown f", after: "ox"), -2, "the two since, in one move")
        XCTAssertNil(cursor.takeMove(at: 0.07, before: "the quick brown", after: " fox"), "nothing owed")
    }

    func testAHostThatTellsTwiceOfOneMoveStillHasOneInFlight() {
        var cursor = SpaceCursor(x: 0, time: -1)
        cursor.move(toX: -4.1, at: 0)
        XCTAssertEqual(cursor.takeMove(at: 0, before: "abc", after: "d"), -1)
        cursor.hostChanged(before: "abc", after: "d")
        XCTAssertTrue(cursor.isWaiting(at: 0.01), "told before it moved: still on its way")
        cursor.hostChanged(before: "ab", after: "cd")
        XCTAssertFalse(cursor.isWaiting(at: 0.01), "it moved")
        cursor.move(toX: -12.1, at: 0.03)
        XCTAssertEqual(cursor.takeMove(at: 0.03, before: "ab", after: "cd"), -1)
        cursor.hostChanged(before: "ab", after: "cd")
        XCTAssertTrue(cursor.isWaiting(at: 0.04), "the same move told of twice is no answer to the next")
    }

    func testAHostThatNeverAnswersStillGetsTheNextMoveAfterTheTimeout() {
        var cursor = SpaceCursor(x: 0, time: -1)
        cursor.move(toX: -4.1, at: 0)
        XCTAssertEqual(cursor.takeMove(at: 0, before: "abc", after: ""), -1)
        cursor.move(toX: -12.1, at: 0.03)
        XCTAssertNil(cursor.takeMove(at: 0.05, before: "ab", after: "c"))
        XCTAssertEqual(cursor.takeMove(at: SpaceCursor.echoTimeout, before: "ab", after: "c"), -1)
    }

    func testAStepIsACharacterInTheHostsUnits() {
        var cursor = SpaceCursor(x: 0, time: -1)
        cursor.move(toX: -12.1, at: 0)
        XCTAssertEqual(cursor.takeMove(at: 0, before: "a👍🏽", after: ""), -5, "back over 👍🏽 (four units) and a")
        cursor.hostChanged(before: "", after: "a👍🏽")
        cursor.move(toX: -6, at: 0.03)
        XCTAssertEqual(cursor.takeMove(at: 0.03, before: "a", after: "👍🏽b"), 4, "and forward over 👍🏽 alone")
        XCTAssertEqual(cursor.sentUnits, -1)
    }

    func testPastTheHostsContextItStepsOneUnitOverALineBreak() {
        var cursor = SpaceCursor(x: 0, time: -1)
        cursor.move(toX: -28.1, at: 0)
        XCTAssertEqual(cursor.pending, -4)
        XCTAssertEqual(cursor.takeMove(at: 0, before: "ab", after: "cd"), -2, "what the host shows")
        cursor.hostChanged(before: "", after: "abcd")
        XCTAssertEqual(cursor.takeMove(at: 0.02, before: "", after: "abcd"), -1, "then the line break before it")
        cursor.hostChanged(before: "one line", after: "")
        XCTAssertEqual(cursor.takeMove(at: 0.03, before: "one line", after: ""), -1, "and on into the line before")
        XCTAssertEqual(cursor.pending, 0)
    }

    func testAtTheTextsStartTheTravelPastItGoes() {
        var cursor = SpaceCursor(x: 0, time: -1)
        cursor.move(toX: -12.1, at: 0)
        XCTAssertEqual(cursor.takeMove(at: 0, before: "", after: "hello"), -1, "a step past what the host shows")
        cursor.move(toX: -100, at: 0.01)
        // No answer, and the host's context as it was: it ignored the step at the text's start.
        XCTAssertNil(cursor.takeMove(at: SpaceCursor.echoTimeout, before: "", after: "hello"))
        XCTAssertEqual(cursor.pending, 0, "the travel past the start is gone")
        XCTAssertEqual(cursor.sentUnits, 0)
        cursor.move(toX: -95.9, at: 0.2)
        XCTAssertEqual(cursor.pending, 1, "coming back moves it at once")
        XCTAssertEqual(cursor.takeMove(at: 0.2, before: "", after: "hello"), 1)
    }
}

/// The engine with Jex's space bar: one move in flight, the rest coalesced, nothing per step
/// but the move itself.
@MainActor
final class SpaceCursorEngineTests: XCTestCase {
    private final class SlowHost: FixtureTextTarget {
        var moves: [Int] = []

        override func adjustTextPosition(byCharacterOffset offset: Int) {
            moves.append(offset)
            super.adjustTextPosition(byCharacterOffset: offset)
        }
    }

    /// A host that shares only the cursor's paragraph, as many apps do.
    private final class ParagraphHost: FixtureTextTarget {
        var moves: [Int] = []

        override var documentContextBeforeInput: String? {
            super.documentContextBeforeInput.map { String($0.split(separator: "\n", omittingEmptySubsequences: false).last ?? "") }
        }

        override var documentContextAfterInput: String? {
            super.documentContextAfterInput.map { String($0.split(separator: "\n", omittingEmptySubsequences: false).first ?? "") }
        }

        override func adjustTextPosition(byCharacterOffset offset: Int) {
            moves.append(offset)
            super.adjustTextPosition(byCharacterOffset: offset)
        }
    }

    private func makeParagraphEngine(text: String) -> (FullKeyboardEngine, ParagraphHost) {
        suiteName = "SpaceCursorEngineTests-\(UUID().uuidString)"
        let host = ParagraphHost(text: text)
        host.autocapitalizationType = UITextAutocapitalizationType.none
        let engine = FullKeyboardEngine(target: host, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: UserDefaults(suiteName: suiteName)!)))
        engine.width = 402
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
        return (engine, host)
    }

    private var suiteName = ""
    private var now: TimeInterval = 100

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeEngine(text: String) -> (FullKeyboardEngine, SlowHost) {
        suiteName = "SpaceCursorEngineTests-\(UUID().uuidString)"
        let host = SlowHost(text: text)
        host.autocapitalizationType = UITextAutocapitalizationType.none
        let engine = FullKeyboardEngine(target: host, autocorrect: AutocorrectEngine(learnedWords: LearnedWordsStore(defaults: UserDefaults(suiteName: suiteName)!)))
        engine.width = 402
        engine.clock = { [unowned self] in self.now }
        engine.configureForField()
        return (engine, host)
    }

    func testItIsTheDefaultAndHoldsShorterThanTheTrackpad() {
        let (engine, _) = makeEngine(text: "")
        XCTAssertFalse(engine.trackpad2D)
        XCTAssertEqual(engine.spaceHoldDelay, FullKeyboardEngine.spaceCursorHoldDelay)
        XCTAssertLessThan(engine.spaceHoldDelay, FullKeyboardEngine.trackpadHoldDelay)
        engine.trackpad2D = true
        XCTAssertEqual(engine.spaceHoldDelay, FullKeyboardEngine.trackpadHoldDelay)
        XCTAssertFalse(FullKeyboardSettings(defaults: UserDefaults(suiteName: suiteName)!).trackpad2D)
    }

    func testTheEnginesCursorTakesTheCursorSpeed() throws {
        let (fresh, _) = makeEngine(text: "")
        XCTAssertEqual(fresh.spaceCursorSpeed, .normal)
        let settings = FullKeyboardSettings(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(settings.cursorSpeed, .normal, "Normal by default")
        settings.cursorSpeed = .slow
        XCTAssertEqual(settings.cursorSpeed, .slow)
        for speed in SpaceCursorSpeed.allCases {
            let (engine, host) = makeEngine(text: "the quick brown fox jumps over")
            engine.spaceCursorSpeed = speed
            let space = try XCTUnwrap(engine.layout.key(.space)).frame
            let start = CGPoint(x: space.midX, y: space.midY)
            engine.touchBegan(id: 1, at: start)
            engine.holdSpace(forTouch: 1)
            XCTAssertEqual(try XCTUnwrap(engine.touches[1]?.spaceCursor).scale, speed.scale)
            // 40 pt left at 240 pt/s (no gain), the host answering each move.
            for i in 1...20 {
                now += 1.0 / 120
                engine.touchMoved(id: 1, to: CGPoint(x: start.x - 2 * CGFloat(i), y: start.y), time: now)
                engine.textDidChange()
            }
            XCTAssertEqual(host.moves.reduce(0, +), [SpaceCursorSpeed.slow: -3, .normal: -5, .fast: -7][speed], "\(speed)")
            engine.touchEnded(id: 1, at: CGPoint(x: start.x - 40, y: start.y))
        }
    }

    func testOneMoveInFlightTheRestAsOneOnTheAnswer() throws {
        let (engine, host) = makeEngine(text: "hello there world")
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let start = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: start)
        engine.holdSpace(forTouch: 1)
        XCTAssertTrue(engine.isTrackpadActive)
        // 8 pt each 25 ms (320 pt/s, no gain), the host not answering yet.
        for i in 1...3 {
            now += 0.025
            engine.touchMoved(id: 1, to: CGPoint(x: start.x - 8 * CGFloat(i) + 3, y: start.y), time: now)
        }
        XCTAssertEqual(host.moves, [-1], "the first step went; the two since wait for the host")
        engine.textDidChange()
        XCTAssertEqual(host.moves, [-1, -2], "the host answered: the two as one move")
        XCTAssertEqual(host.cursorIndex, 14)
        now += 0.05
        engine.touchMoved(id: 1, to: CGPoint(x: start.x - 36, y: start.y), time: now)
        XCTAssertEqual(host.moves, [-1, -2], "waiting for the host again")
        engine.touchEnded(id: 1, at: CGPoint(x: start.x - 36, y: start.y))
        XCTAssertEqual(host.moves, [-1, -2, -1], "the finger lifting sends what's left")
        XCTAssertEqual(host.cursorIndex, 13)
        XCTAssertEqual(host.text, "hello there world", "no space typed")
        XCTAssertFalse(engine.isTrackpadActive)
    }

    /// Holds the space bar and drags `dy` points in 2 pt frames (240 pt/s, no gain), the host
    /// answering every move, with a 0.3 pt sideways drift.
    private func drag(_ engine: FullKeyboardEngine, from start: CGPoint, dy: CGFloat, x: CGFloat = 0) -> CGPoint {
        var point = start
        let frames = Int(abs(dy) / 2)
        for i in 1...frames {
            now += 1.0 / 120
            point = CGPoint(x: start.x + x + 0.3 * CGFloat(i % 2), y: start.y + (dy < 0 ? -2 : 2) * CGFloat(i))
            engine.touchMoved(id: 1, to: point, time: now)
            engine.textDidChange()
        }
        return point
    }

    func testUpAndDownMoveALineAndKeepTheColumn() throws {
        let (engine, host) = makeEngine(text: "one two three\nfour five six\nseven eight nine")
        host.adjustTextPosition(byCharacterOffset: -10) // "seven |eight nine"
        host.moves.removeAll()
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let start = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: start)
        engine.holdSpace(forTouch: 1)
        // 24 pt up: one line, "four f|ive six".
        let up = drag(engine, from: start, dy: -24)
        XCTAssertEqual(host.cursorIndex, 14 + 6)
        // 20 more: the next, "one tw|o three".
        let higher = drag(engine, from: up, dy: -20)
        XCTAssertEqual(host.cursorIndex, 6)
        // Back down where the finger began: the same character.
        _ = drag(engine, from: higher, dy: 44)
        XCTAssertEqual(host.cursorIndex, 34)
        XCTAssertLessThanOrEqual(host.moves.count, 4, "one move per line")
        engine.touchEnded(id: 1, at: start)
        XCTAssertEqual(host.cursorIndex, 34)
        XCTAssertEqual(host.text, "one two three\nfour five six\nseven eight nine", "no space typed")
    }

    func testAWobbleAlongDoesNotChangeTheLine() throws {
        let (engine, host) = makeEngine(text: "one two three\nfour five six\nseven eight nine")
        host.adjustTextPosition(byCharacterOffset: -16) // "|seven eight nine"
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let start = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: start)
        engine.holdSpace(forTouch: 1)
        for i in 1...120 {
            now += 1.0 / 120
            let t = CGFloat(i) / 120
            engine.touchMoved(id: 1, to: CGPoint(x: start.x + 100 * t, y: start.y - 8 * sin(t * 6 * .pi) - 25 * t), time: now)
            engine.textDidChange()
        }
        engine.touchEnded(id: 1, at: CGPoint(x: start.x + 100, y: start.y - 25))
        XCTAssertEqual(host.cursorIndex, 28 + 13, "100 pt along: 13 characters, on the same line")
    }

    func testALineMoveFinishesAfterTheFingerLifts() throws {
        let (engine, host) = makeParagraphEngine(text: "first line\nsecond")
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let start = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: start)
        engine.holdSpace(forTouch: 1)
        for i in 1...12 {
            now += 1.0 / 120
            engine.touchMoved(id: 1, to: CGPoint(x: start.x, y: start.y - 2 * CGFloat(i)), time: now)
        }
        engine.touchEnded(id: 1, at: CGPoint(x: start.x, y: start.y - 24))
        XCTAssertEqual(host.moves, [-6], "to the paragraph's start; the rest waits for the host")
        XCTAssertNotNil(engine.liftedSpaceCursor)
        engine.textDidChange()
        XCTAssertEqual(host.moves, [-6, -1], "over the line break")
        engine.textDidChange()
        XCTAssertEqual(host.moves, [-6, -1, -4], "into the column the line began from")
        XCTAssertEqual(host.cursorIndex, 6)
        engine.textDidChange()
        XCTAssertNil(engine.liftedSpaceCursor)
    }

    func testThe2DTrackpadStillMovesUpALine() throws {
        let (engine, host) = makeEngine(text: "one two three\nfour five six")
        engine.trackpad2D = true
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let start = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: start)
        engine.holdSpace(forTouch: 1)
        engine.touchMoved(id: 1, to: CGPoint(x: start.x, y: start.y - 30))
        engine.touchEnded(id: 1, at: CGPoint(x: start.x, y: start.y - 30))
        XCTAssertLessThanOrEqual(host.cursorIndex, 13, "up onto the first line")
    }
}
