import UIKit
import WebKit
import XCTest
@testable import HEX

/// Opt-in (`JEX_CURSOR_PROBE=<dir>`): drives the space bar's cursor through `FullKeyboardEngine`,
/// in real time at 120 Hz, against three real host views in the test host's window: a
/// Messages-like `UITextView` (290 pt wide, 17 pt), a Notes-like long `UITextView` (a 28 pt bold
/// title over 17 pt body) and a `WKWebView` textarea (16 px). Each host behaves as a keyboard's
/// proxy does: its context is the cursor's paragraph as the host has it now, a cursor move lands
/// after an IPC hop (`JEX_CURSOR_LATENCY_MS`, 10 by default) or never, past the text's start or
/// end, and the keyboard hears `textDidChange` once it has. It writes one line per move sent and
/// a summary per host and gesture to `<dir>/probe-<label>.ndjson` and `summary-<label>.txt`.
@MainActor
final class SpaceCursorProbeTests: XCTestCase {
    /// The default cursor must cross a hard line break even when the proxy returns nil for
    /// the empty side at the paragraph boundary. Test both a new install and the Labs migration.
    func testDefaultSpaceCursorDragsVerticallyAfterFreshInstallAndRetiredLabsUpgrade() async throws {
        let window = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
        )
        for upgrade in [false, true] {
            let suite = "DefaultSpaceCursor-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = FullKeyboardSettings(defaults: defaults)
            if upgrade {
                settings.trackpad2D = true
                settings.trackpadHaptics = true
            }
            RetiredLabs.applyOnce(to: defaults)

            let host = TextViewHost(
                name: "short lines", window: window, frame: CGRect(x: 0, y: 0, width: 290, height: 160),
                latency: 0.01, configure: { $0.text = "First!\nMiddle\nThird!" }, caret: 9
            )
            defer { host.tearDown() }
            host.nilForEmptyContext = true
            let keyboard = FullKeyboardView(model: KeyboardViewModel(), target: host)
            keyboard.syncSettings(settings)
            let engine = keyboard.engine
            XCTAssertFalse(engine.trackpad2D)
            host.onEcho = { [weak keyboard] in keyboard?.textDidChange() }
            let space = try XCTUnwrap(engine.layout.key(.space)).frame
            let origin = CGPoint(x: space.midX, y: space.midY)
            engine.touchBegan(id: 1, at: origin)
            engine.holdSpace(forTouch: 1)
            XCTAssertTrue(engine.isTrackpadActive)
            try await pump(0.1)

            let below = CGPoint(x: origin.x, y: origin.y + 25)
            engine.touchMoved(id: 1, to: below)
            try await pump(0.5)
            XCTAssertEqual(host.caret, 16, "Down must reach the same column (upgrade=\(upgrade))")
            engine.touchMoved(id: 1, to: origin)
            try await pump(0.5)
            engine.touchEnded(id: 1, at: origin)
            XCTAssertEqual(host.caret, 9, "Up must return to the original column (upgrade=\(upgrade))")
            XCTAssertEqual(host.sent.compactMap(\.caretAfter), [13, 14, 16, 14, 13, 9])
            XCTAssertTrue(host.sent.allSatisfy { $0.inFlightAtSend == 0 && !$0.ignored })
        }
    }

    func testProbeTheSpaceBarCursorInRealHosts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["JEX_CURSOR_PROBE"] else {
            throw XCTSkip("set JEX_CURSOR_PROBE=<dir> to probe the space bar's cursor")
        }
        let label = environment["JEX_CURSOR_LABEL"] ?? "run"
        let latency = (Double(environment["JEX_CURSOR_LATENCY_MS"] ?? "") ?? 10) / 1000
        let window = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first,
            "no window in the test host"
        )
        let model = TypingDecoderModel.bundled("en")
        let checker = SystemTextChecker()
        checker.warmUp()
        var lines: [String] = []
        var summary = "label=\(label) latency=\(Int(latency * 1000))ms neuralLM=\(ContextLanguageModel.bundled != nil)"
            + " rowLength=\(FullKeyboardEngine.spaceCursorRowLength(forWidth: 402))\n"
        summary += "host      gesture        calls maxInFl lat50 lat95  sent  moved  ignored  lines  move50 move95 moveMax echoMax  lift\n"
        var vertical = "host      start      gesture           calls maxInFl caret0 caret1 para0 para1 col0 col1 row0 row1   x0    x1  ignored  lift\n"
        let hosts: [() async throws -> ProbeHost] = [
            { try MessagesHost(window: window, latency: latency) },
            { try NotesHost(window: window, latency: latency) },
            { try await WebHost(window: window, latency: latency) },
        ]
        for makeHost in hosts {
            for gesture in ProbeGesture.all {
                let host = try await makeHost()
                defer { host.tearDown() }
                let result = try await run(gesture, on: host, model: model, checker: checker)
                lines += result.lines
                summary += result.summary + "\n"
            }
            let measured = try await makeHost()
            summary += "\(measured.name) rows of the cursor's paragraph: \(try await measured.rowLengths().map(String.init).joined(separator: ","))\n"
            measured.tearDown()
            for (start, gestures) in ProbeStart.scenarios {
                for gesture in gestures {
                    let host = try await makeHost()
                    defer { host.tearDown() }
                    if case .initial = start {} else {
                        guard let caret = start.caret(in: host.text) else { continue }
                        try await host.place(caret)
                    }
                    let result = try await run(gesture, on: host, model: model, checker: checker, start: start)
                    lines += result.lines
                    vertical += result.summary + "\n"
                }
            }
        }
        summary += "\n" + vertical
        let dir = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: dir.appendingPathComponent("probe-\(label).ndjson"), atomically: true, encoding: .utf8)
        try summary.write(to: dir.appendingPathComponent("summary-\(label).txt"), atomically: true, encoding: .utf8)
        print(summary)
    }

    private struct Result {
        var lines: [String]
        var summary: String
    }

    private func run(
        _ gesture: ProbeGesture, on host: ProbeHost, model: TypingDecoderModel?, checker: SystemTextChecker, start spot: ProbeStart? = nil
    ) async throws -> Result {
        let suite = "SpaceCursorProbe-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let autocorrect = AutocorrectEngine(checker: checker, learnedWords: LearnedWordsStore(defaults: defaults))
        autocorrect.decoder = model.map { TypingDecoder(model: $0) }
        let engine = FullKeyboardEngine(target: host, autocorrect: autocorrect)
        engine.width = 402
        engine.letterOdds = model
        engine.language = .english
        SpaceCursorProbeConfig.apply(to: engine)
        engine.configureForField()
        var echoMs: [Double] = []
        host.onEcho = {
            let started = CACurrentMediaTime()
            engine.textDidChange()
            echoMs.append((CACurrentMediaTime() - started) * 1000)
        }
        let startCaret = host.caret
        let startLine = host.caretLine
        let startX = host.caretX
        let space = try XCTUnwrap(engine.layout.key(.space)).frame
        let origin = CGPoint(x: space.midX, y: space.midY)
        engine.touchBegan(id: 1, at: origin)
        engine.holdSpace(forTouch: 1)
        try await pump(0.05)
        var moveMs: [Double] = []
        let frame = 1.0 / 120
        let started = CACurrentMediaTime()
        var k = 1
        while Double(k) * frame <= gesture.duration {
            let due = started + Double(k) * frame
            try await pump(until: due)
            let offset = gesture.finger(Double(k) * frame)
            let t0 = CACurrentMediaTime()
            engine.touchMoved(id: 1, to: CGPoint(x: origin.x + offset.dx, y: origin.y + offset.dy), time: t0)
            moveMs.append((CACurrentMediaTime() - t0) * 1000)
            k += 1
        }
        let end = gesture.finger(gesture.duration)
        let sentBeforeLift = host.sent.reduce(0) { $0 + $1.offset }
        engine.touchEnded(id: 1, at: CGPoint(x: origin.x + end.dx, y: origin.y + end.dy))
        let liftOffset = host.sent.reduce(0) { $0 + $1.offset } - sentBeforeLift
        try await pump(0.4)
        let moves = host.sent
        var lines: [String] = []
        for move in moves {
            let latencyMs = move.applied.map { String(format: "%.1f", ($0 - move.sentAt) * 1000) } ?? "null"
            lines.append(
                "{\"label\":\"\(SpaceCursorProbeConfig.mode)\",\"host\":\"\(host.name)\",\"start\":\"\(spot?.name ?? "initial")\",\"gesture\":\"\(gesture.name)\",\"t\":\(String(format: "%.4f", move.sentAt - started)),"
                    + "\"offset\":\(move.offset),\"inFlight\":\(move.inFlightAtSend),\"latencyMs\":\(latencyMs),"
                    + "\"caretAfter\":\(move.caretAfter.map(String.init) ?? "null"),\"lineAfter\":\(move.lineAfter.map(String.init) ?? "null"),\"ignored\":\(move.ignored)}"
            )
        }
        let latencies = moves.compactMap { move in move.applied.map { ($0 - move.sentAt) * 1000 } }
        let sent = moves.reduce(0) { $0 + $1.offset }
        let moved = host.caret - startCaret
        let ignored = moves.filter(\.ignored).count
        // Distinct lines the host's caret visited, less the one it started on.
        var visited: [Int] = []
        for move in moves { if let line = move.lineAfter, visited.last != line { visited.append(line) } }
        let lineChanges = visited.filter { $0 != startLine }.isEmpty ? 0 : Set(visited).count - (visited.contains(startLine) ? 1 : 0)
        if let spot {
            let text = host.text as String
            func place(_ caret: Int) -> (para: Int, col: Int) {
                let head = (text as NSString).substring(to: caret)
                let para = head.filter { $0 == "\n" }.count
                let col = head.split(separator: "\n", omittingEmptySubsequences: false).last.map { $0.count } ?? 0
                return (para, col)
            }
            let a = place(startCaret), b = place(host.caret)
            let row = host.name.padding(toLength: 10, withPad: " ", startingAt: 0)
                + spot.name.padding(toLength: 11, withPad: " ", startingAt: 0)
                + gesture.name.padding(toLength: 17, withPad: " ", startingAt: 0) + String(
                format: "%6d %7d %6d %6d %5d %5d %4d %4d %4d %4d %5.0f %5.0f %8d %5d",
                moves.count, moves.map(\.inFlightAtSend).max() ?? 0, startCaret, host.caret, a.para, b.para, a.col, b.col,
                startLine, host.caretLine, startX, host.caretX, ignored, liftOffset
            )
            return Result(lines: lines, summary: row)
        }
        let summary = host.name.padding(toLength: 10, withPad: " ", startingAt: 0)
            + gesture.name.padding(toLength: 17, withPad: " ", startingAt: 0) + String(
            format: "%5d %7d %5.1f %5.1f %5d %6d %8d %6d %6.2f %6.2f %7.2f %7.2f %5d",
            moves.count, moves.map(\.inFlightAtSend).max() ?? 0,
            percentile(latencies, 0.5), percentile(latencies, 0.95), sent, moved, ignored, lineChanges,
            percentile(moveMs, 0.5), percentile(moveMs, 0.95), moveMs.max() ?? 0, echoMs.max() ?? 0, liftOffset
        )
        return Result(lines: lines, summary: summary)
    }

    private func pump(_ seconds: TimeInterval) async throws {
        try await pump(until: CACurrentMediaTime() + seconds)
    }

    /// Runs the main run loop (the hosts' IPC hops and web views' replies) until `time`.
    private func pump(until time: CFTimeInterval) async throws {
        while CACurrentMediaTime() < time {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: min(0.001, max(0, time - CACurrentMediaTime()))))
            await Task.yield()
        }
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
    }
}

/// How the probe sets the engine's cursor mode (`JEX_CURSOR_MODE`).
@MainActor
enum SpaceCursorProbeConfig {
    static var mode: String { ProcessInfo.processInfo.environment["JEX_CURSOR_MODE"] ?? "default" }

    static func apply(to engine: FullKeyboardEngine) {
        engine.trackpad2D = mode == "2d"
    }
}

/// A finger on the space bar after the hold: its offset from where it went down, `t` seconds in.
struct ProbeGesture {
    let name: String
    let duration: TimeInterval
    let finger: (TimeInterval) -> CGVector

    static let all: [ProbeGesture] = [
        // Careful repositioning: 60 pt left at 50 pt/s.
        ProbeGesture(name: "slow-left-60", duration: 1.2) { t in CGVector(dx: -50 * t, dy: 0) },
        // A flick 150 pt left in 0.2 s, then still.
        ProbeGesture(name: "fast-left-150", duration: 0.5) { t in CGVector(dx: -150 * min(1, t / 0.2), dy: 0) },
        // There and back: 80 pt left and 80 right, so it should end where it began.
        ProbeGesture(name: "back-forth-80", duration: 0.8) { t in CGVector(dx: t < 0.4 ? -200 * t : -80 + 200 * (t - 0.4), dy: 0) },
        // 100 pt right, flat, and the same with a thumb's wobble (±6 pt) and a 12 pt drift down.
        ProbeGesture(name: "flat-right-100", duration: 1.0) { t in CGVector(dx: 100 * t, dy: 0) },
        ProbeGesture(name: "wobble-right-100", duration: 1.0) { t in CGVector(dx: 100 * t, dy: 6 * sin(t * 2 * .pi * 3) + 12 * t) },
        // Up 40 pt: meaning a line or two up.
        ProbeGesture(name: "up-40", duration: 0.4) { t in CGVector(dx: 0, dy: -100 * t) },
        // A harder wobble along: ±8 pt three times a second and a 25 pt drift, as a thumb arcs.
        ProbeGesture(name: "wobble8-right-100", duration: 1.0) { t in CGVector(dx: 100 * t, dy: 8 * sin(t * 2 * .pi * 3) + 25 * t) },
    ]

    /// Up and down, from where `ProbeStart` puts the cursor.
    static let vertical: [ProbeGesture] = [
        // One line up, one down: 24 pt at 80 pt/s.
        ProbeGesture(name: "v-up-24", duration: 0.3) { t in CGVector(dx: 0, dy: -80 * t) },
        ProbeGesture(name: "v-down-24", duration: 0.3) { t in CGVector(dx: 0, dy: 80 * t) },
        // Three lines up: 60 pt at 100 pt/s.
        ProbeGesture(name: "v-up-60", duration: 0.6) { t in CGVector(dx: 0, dy: -100 * t) },
        // Up three and back down where it began: the same character.
        ProbeGesture(name: "v-up-down-60", duration: 1.2) { t in CGVector(dx: 0, dy: t < 0.6 ? -100 * t : -60 + 100 * (t - 0.6)) },
        // Down three and back up.
        ProbeGesture(name: "v-down-up-60", duration: 1.2) { t in CGVector(dx: 0, dy: t < 0.6 ? 100 * t : 60 - 100 * (t - 0.6)) },
        // Three lines up drifting 15 pt sideways: the column stays.
        ProbeGesture(name: "v-up-drift-60", duration: 0.6) { t in CGVector(dx: 25 * t, dy: -100 * t) },
        // A flick 90 pt up in 0.15 s, then still: many lines, one move at a time.
        ProbeGesture(name: "v-flick-up-90", duration: 0.5) { t in CGVector(dx: 0, dy: -90 * min(1, t / 0.15)) },
    ]

    static let edgeUp = ProbeGesture(name: "edge-up-60", duration: 0.6) { t in CGVector(dx: 0, dy: -100 * t) }
    static let edgeDown = ProbeGesture(name: "edge-down-60", duration: 0.6) { t in CGVector(dx: 0, dy: 100 * t) }
}

/// Where a vertical probe puts the cursor before the hold.
enum ProbeStart {
    /// Where the host put it.
    case initial
    /// `column` characters into the first line.
    case firstLine(Int)
    /// `column` characters into the last line.
    case lastLine(Int)
    /// `offset` characters into the first `text`.
    case inText(String, Int)

    static let scenarios: [(ProbeStart, [ProbeGesture])] = [
        (.initial, ProbeGesture.vertical),
        (.inText("\nEggs", 3), ProbeGesture.vertical),
        (.firstLine(4), [ProbeGesture.edgeUp, ProbeGesture.vertical[1]]),
        (.lastLine(4), [ProbeGesture.edgeDown, ProbeGesture.vertical[0]]),
    ]

    var name: String {
        switch self {
        case .initial: "initial"
        case let .firstLine(c): "first+\(c)"
        case let .lastLine(c): "last+\(c)"
        case let .inText(t, c): "\(t.trimmingCharacters(in: .newlines))+\(c)"
        }
    }

    func caret(in text: NSString) -> Int? {
        switch self {
        case .initial: return nil
        case let .firstLine(c): return min(c, text.length)
        case let .lastLine(c):
            let found = text.range(of: "\n", options: .backwards)
            return found.location == NSNotFound ? min(c, text.length) : min(found.location + 1 + c, text.length)
        case let .inText(t, c):
            let found = text.range(of: t)
            return found.location == NSNotFound ? nil : found.location + (t.hasPrefix("\n") ? 1 : 0) + c
        }
    }
}

/// A host field as a keyboard's proxy sees it.
@MainActor
class ProbeHost: KeyboardTextTarget {
    struct Move {
        var offset: Int
        var sentAt: CFTimeInterval
        var inFlightAtSend: Int
        var applied: CFTimeInterval?
        var caretAfter: Int?
        var lineAfter: Int?
        var ignored = false
    }

    let name: String
    let latency: TimeInterval
    var onEcho: (() -> Void)?
    var nilForEmptyContext = false
    private(set) var sent: [Move] = []
    private var inFlight = 0

    init(name: String, latency: TimeInterval) {
        self.name = name
        self.latency = latency
    }

    /// The whole text and the caret, in UTF-16 units, as the host has them now.
    var text: NSString { "" }
    var caret: Int { 0 }
    var caretLine: Int { 0 }
    /// The caret's x in the field, in points.
    var caretX: CGFloat { 0 }
    /// Puts the caret at `caret` before a gesture.
    func place(_ caret: Int) async throws {}
    /// How many characters each row the host wraps the cursor's paragraph into holds.
    func rowLengths() async throws -> [Int] { [] }
    func setCaret(_ caret: Int, done: @escaping () -> Void) { done() }
    func tearDown() {}

    var documentContextBeforeInput: String? {
        let found = text.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: caret))
        let start = found.location == NSNotFound ? 0 : found.location + 1
        if nilForEmptyContext, start == caret { return nil }
        return text.substring(with: NSRange(location: start, length: caret - start))
    }

    var documentContextAfterInput: String? {
        let rest = NSRange(location: caret, length: text.length - caret)
        let found = text.range(of: "\n", range: rest)
        let end = found.location == NSNotFound ? text.length : found.location
        if nilForEmptyContext, end == caret { return nil }
        return text.substring(with: NSRange(location: caret, length: end - caret))
    }

    var hasText: Bool { text.length > 0 }
    var autocapitalizationType: UITextAutocapitalizationType? { .sentences }
    var keyboardType: UIKeyboardType? { .default }
    var returnKeyType: UIReturnKeyType? { .default }
    var keyboardAppearance: UIKeyboardAppearance? { .default }
    var smartQuotesType: UITextSmartQuotesType? { .default }
    var smartDashesType: UITextSmartDashesType? { .default }
    func insertText(_ text: String) {}
    func deleteBackward() {}

    /// As the proxy: the move lands after the IPC hop, from wherever the host's caret is then;
    /// one past the text's start or end is ignored and never answered.
    func adjustTextPosition(byCharacterOffset offset: Int) {
        let index = sent.count
        sent.append(Move(offset: offset, sentAt: CACurrentMediaTime(), inFlightAtSend: inFlight))
        inFlight += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + latency) { [weak self] in
            guard let self else { return }
            let target = self.caret + offset
            guard target >= 0, target <= self.text.length else {
                self.inFlight -= 1
                self.sent[index].ignored = true
                return
            }
            self.setCaret(target) {
                self.inFlight -= 1
                self.sent[index].applied = CACurrentMediaTime()
                self.sent[index].caretAfter = self.caret
                self.sent[index].lineAfter = self.caretLine
                self.onEcho?()
            }
        }
    }
}

private let probeParagraphs = [
    "Hey are you coming tonight? I was thinking we could grab tacos first and then walk over, unless you'd rather meet there 🌮👍🏽",
    "Milk, eggs, the good bread, two lemons and whatever coffee is on sale this week.",
    "Call the plumber about the upstairs sink before Thursday; it's dripping again.",
    "Book review notes: the second half drags, but the ending is worth it.",
    "Ideas for the talk: start with the failure, show the graph, then the fix.",
]

private func notesText() -> String {
    var lines = ["Groceries and plans"]
    for i in 0..<14 { lines.append(probeParagraphs[1 + i % 4]) }
    // Short lines, then a long paragraph that wraps over several rows, then more.
    lines += ["Milk", "Eggs", "Bread", "Two lemons"]
    lines.append((1...4).map { probeParagraphs[$0] }.joined(separator: " "))
    for i in 0..<12 { lines.append(probeParagraphs[1 + i % 4]) }
    return lines.joined(separator: "\n")
}

/// A UITextView in the test host's window.
@MainActor
class TextViewHost: ProbeHost {
    let view: UITextView

    init(name: String, window: UIWindow, frame: CGRect, latency: TimeInterval, configure: (UITextView) -> Void, caret: Int) {
        view = UITextView(frame: frame)
        super.init(name: name, latency: latency)
        configure(view)
        window.addSubview(view)
        view.layoutIfNeeded()
        view.selectedRange = NSRange(location: caret, length: 0)
    }

    override var text: NSString { view.textStorage.string as NSString }
    override var caret: Int { view.selectedRange.location }

    override var caretLine: Int {
        guard let position = view.selectedTextRange?.start else { return 0 }
        let rect = view.caretRect(for: position)
        let line = view.font?.lineHeight ?? 20
        return Int((rect.midY / line).rounded(.down))
    }

    override var caretX: CGFloat {
        guard let position = view.selectedTextRange?.start else { return 0 }
        return view.caretRect(for: position).minX
    }

    override func place(_ caret: Int) async throws {
        view.selectedRange = NSRange(location: caret, length: 0)
    }

    override func rowLengths() async throws -> [Int] {
        let paragraph = text.paragraphRange(for: NSRange(location: caret, length: 0))
        let glyphs = view.layoutManager.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
        var rows: [Int] = []
        view.layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, range, _ in
            let chars = self.view.layoutManager.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            let clipped = NSIntersectionRange(chars, paragraph)
            rows.append((self.text.substring(with: clipped) as String).count)
        }
        return rows
    }

    override func setCaret(_ caret: Int, done: @escaping () -> Void) {
        view.selectedRange = NSRange(location: caret, length: 0)
        done()
    }

    override func tearDown() { view.removeFromSuperview() }
}

@MainActor
final class MessagesHost: TextViewHost {
    init(window: UIWindow, latency: TimeInterval) throws {
        // A draft with line breaks and a paragraph that wraps over four rows.
        let text = "Running late!\n" + probeParagraphs[0] + "\nOk see you soon\nX"
        super.init(name: "messages", window: window, frame: CGRect(x: 56, y: 300, width: 290, height: 220), latency: latency, configure: {
            $0.font = .systemFont(ofSize: 17)
            $0.text = text
        }, caret: 14 + 60)
    }
}

@MainActor
final class NotesHost: TextViewHost {
    init(window: UIWindow, latency: TimeInterval) throws {
        let text = notesText()
        super.init(name: "notes", window: window, frame: CGRect(x: 16, y: 60, width: 370, height: 700), latency: latency, configure: { view in
            let body = UIFont.preferredFont(forTextStyle: .body)
            let attributed = NSMutableAttributedString(string: text, attributes: [.font: body])
            let title = (text as NSString).range(of: "\n").location
            attributed.addAttribute(.font, value: UIFont.systemFont(ofSize: 28, weight: .bold), range: NSRange(location: 0, length: title))
            view.attributedText = attributed
        }, caret: (text as NSString).range(of: "on sale this week. Call the plumber").location + 30)
    }

    override var caretLine: Int {
        guard let position = view.selectedTextRange?.start else { return 0 }
        return Int((view.caretRect(for: position).midY / UIFont.preferredFont(forTextStyle: .body).lineHeight).rounded(.down))
    }
}

/// A textarea in a WKWebView: every read and move goes through JavaScript, as a web view's own
/// proxy answers asynchronously.
@MainActor
final class WebHost: ProbeHost {
    let view: WKWebView
    private let waiter = LoadWaiter()
    private var value: NSString = ""
    private var position = 0
    private var line = 0
    private var x: CGFloat = 0

    init(window: UIWindow, latency: TimeInterval) async throws {
        view = WKWebView(frame: CGRect(x: 16, y: 60, width: 370, height: 700))
        super.init(name: "web", latency: latency)
        window.addSubview(view)
        view.navigationDelegate = waiter
        let text = (0..<12).map { probeParagraphs[$0 % probeParagraphs.count] }.joined(separator: "\n")
        let json = String(data: try JSONEncoder().encode(text), encoding: .utf8)!
        let html = """
        <html><head><meta name="viewport" content="width=device-width"></head><body style="margin:0">
        <textarea id="t" style="font: 16px -apple-system; line-height: 22px; width: 340px; height: 600px; padding: 4px; border: 0"></textarea>
        <script>
        const t = document.getElementById('t'); t.value = \(json);
        function caretLine(p) {
          const m = document.createElement('div'); const s = getComputedStyle(t);
          for (const k of ['font', 'lineHeight', 'width', 'padding', 'whiteSpace', 'wordWrap', 'boxSizing', 'letterSpacing']) m.style[k] = s[k];
          m.style.whiteSpace = 'pre-wrap'; m.style.position = 'absolute'; m.style.visibility = 'hidden';
          m.textContent = t.value.substring(0, p); const mark = document.createElement('span'); mark.textContent = '|'; m.appendChild(mark);
          document.body.appendChild(m); const y = mark.offsetTop; const x = mark.offsetLeft; m.remove(); return [Math.floor(y / 22), x];
        }
        function move(o) { const p = t.selectionStart + o; if (p < 0 || p > t.value.length) return null; t.setSelectionRange(p, p); return [p].concat(caretLine(p)); }
        function place(p) { t.setSelectionRange(p, p); return [t.selectionStart].concat(caretLine(t.selectionStart)); }
        </script></body></html>
        """
        await withCheckedContinuation { continuation in
            waiter.loaded = continuation
            view.loadHTMLString(html, baseURL: nil)
        }
        value = text as NSString
        let start = value.length / 2 + 3
        _ = try await view.evaluateJavaScript("t.focus()")
        try await place(start)
    }

    override var text: NSString { value }
    override var caret: Int { position }
    override var caretLine: Int { line }
    override var caretX: CGFloat { x }

    override func rowLengths() async throws -> [Int] {
        let js = """
        (() => { const v = t.value, p = t.selectionStart; let s = v.lastIndexOf('\\n', p - 1) + 1; let e = v.indexOf('\\n', p); if (e < 0) e = v.length;
          const rows = []; let row = caretLine(s)[0], n = 0;
          for (let i = s + 1; i <= e; i++) { const r = caretLine(i)[0]; n++; if (r !== row) { rows.push(n - 1); n = 1; row = r; } }
          rows.push(n); return rows; })()
        """
        return try await view.evaluateJavaScript(js) as? [Int] ?? []
    }

    override func place(_ caret: Int) async throws {
        if let triple = try await view.evaluateJavaScript("place(\(caret))") as? [Int], triple.count == 3 {
            position = triple[0]
            line = triple[1]
            x = CGFloat(triple[2])
        }
    }

    override func adjustTextPosition(byCharacterOffset offset: Int) {
        // The proxy's hop, then the page's own: the move and the caret read back from the page.
        super.adjustTextPosition(byCharacterOffset: offset)
    }

    override func setCaret(_ caret: Int, done: @escaping () -> Void) {
        let offset = caret - position
        view.evaluateJavaScript("move(\(offset))") { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let triple = result as? [Int], triple.count == 3 {
                    self.position = triple[0]
                    self.line = triple[1]
                    self.x = CGFloat(triple[2])
                }
                done()
            }
        }
    }

    override func tearDown() { view.removeFromSuperview() }
}

private final class LoadWaiter: NSObject, WKNavigationDelegate {
    var loaded: CheckedContinuation<Void, Never>?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }
}
