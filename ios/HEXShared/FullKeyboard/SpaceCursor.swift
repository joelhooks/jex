import CoreGraphics
import Foundation

/// Jex's space-bar cursor, the default (Settings › Labs › 2D trackpad keeps Hex's
/// `TrackpadCursor`). A keyboard can only ask the host to move its cursor by an offset
/// (`adjustTextPosition`), with no caret geometry and an answer that comes later, so this mode
/// asks nothing it can't know:
///
/// - Along, as Gboard's and KeyboardKit's space bars are: a character per `pointsPerCharacter`
///   of finger travel on a fixed grid from where the hold began, so going back the same distance
///   comes back to the same character. The cursor goes on across lines as the text runs.
/// - Up and down, a line per `pointsPerLine` past a `lineDeadZone`, on its own grid from the
///   hold (`SpaceCursorLines` works out where a line up or down is). The finger moves one axis
///   at a time (`Axis`): every `axisSegment` of travel counts for the axis it went along, and
///   the other only takes over when it goes `axisRatio` times as far as the first, so a thumb's wobble
///   along never changes the line and a drag up never slides the column.
/// - Light speed gain (`gain(speed:)`): 1 while placing, up to 2 on a long flick.
/// - Moves coalesced: what the finger owes the host waits while a move is still on its way
///   (`inFlightSince`), and goes as one move once the host answers (its context moved) or
///   `echoTimeout` passes, so the host never holds more than one.
/// - Characters, not UTF-16 units: a step over 👍🏽 is one step, measured in the host's context
///   when the host has caught up. Past the context the host shows it steps one unit, which the
///   host takes over a line break or ignores at the text's start or end; an ignored step means
///   the edge, so the finger's travel past it is dropped and coming back moves at once.
nonisolated struct SpaceCursor: Equatable {
    /// Finger travel per character. KeyboardKit's medium is 5 pt; Hex's dictation bar uses 7.5.
    /// 8 is a little steadier than either under a thumb, and with `gain` a 150 pt flick still
    /// goes about 30 characters.
    static let pointsPerCharacter: CGFloat = 8
    /// How long a move waits for the host's answer before the next goes anyway. The
    /// simulator's UITextView answered in about 10 ms; a web view in 20 to 40.
    static let echoTimeout: TimeInterval = 0.08

    /// Finger travel's multiplier at `speed` (points a second): 1 up to 400, rising to 2 at 1,200
    /// and no further.
    static func gain(speed: CGFloat) -> CGFloat {
        1 + min(1, max(0, speed - 400) / 800)
    }

    /// Finger travel up or down before the first line: a sideways drag's drift stays inside it.
    static let lineDeadZone: CGFloat = 16
    /// Finger travel per line after it. The keyboard has about 200 pt above the space bar and
    /// 70 below it (to the screen's edge), so 18 pt with `gain` reaches 4 lines down slowly and
    /// 10 up.
    static let pointsPerLine: CGFloat = 18
    /// How far past a line's mark the finger goes before the line changes, either way, so a
    /// finger resting on the mark doesn't flicker between two lines.
    static let lineHysteresis: CGFloat = 4
    /// Finger travel the axis is judged over.
    static let axisSegment: CGFloat = 10
    /// How much further along the other axis a segment goes before that axis takes over.
    static let axisRatio: CGFloat = 2.5
    /// How a line move that never hears back gives up: the host didn't follow, so the line goes.
    static let lineTimeout: TimeInterval = 0.25

    /// The axis the finger is moving along: only its travel counts.
    enum Axis: Equatable {
        case along
        case upDown
    }

    /// Lines for `travel` up (negative) or down, as a level that changes only `lineHysteresis`
    /// past a mark (from `level`), a line per `pitch` past the dead zone.
    static func lines(for travel: CGFloat, from level: Int, pitch: CGFloat = pointsPerLine) -> Int {
        func raw(_ v: CGFloat) -> Int {
            let a = abs(v)
            guard a >= lineDeadZone else { return 0 }
            let n = 1 + Int(((a - lineDeadZone) / pitch).rounded(.down))
            return v < 0 ? -n : n
        }
        let candidate = raw(travel)
        if candidate > level { return max(level, raw(travel - lineHysteresis)) }
        if candidate < level { return min(level, raw(travel + lineHysteresis)) }
        return level
    }

    /// The middle of `level`'s cell: where the travel goes when travel past the text's edge is
    /// dropped.
    static func travel(forLines level: Int, pitch: CGFloat = pointsPerLine) -> CGFloat {
        guard level != 0 else { return 0 }
        let a = lineDeadZone + CGFloat(abs(level) - 1) * pitch + pitch / 2
        return level < 0 ? -a : a
    }

    /// Travel along the grid since the hold, in points times `gain`.
    private(set) var travel: CGFloat
    /// Characters sent to the host (or dropped at an edge).
    private(set) var sentCharacters = 0
    /// UTF-16 units sent to the host: the gesture's whole move, for the typing log.
    private(set) var sentUnits = 0
    /// When the move on its way to the host went, or nil once it answered.
    private(set) var inFlightSince: TimeInterval?
    /// Travel up (negative) or down since the hold, in points times `gain`.
    private(set) var verticalTravel: CGFloat = 0
    /// The lines `verticalTravel` makes (`lines(for:from:)`).
    private(set) var lineLevel = 0
    /// Lines begun (or dropped at the text's start or end).
    private(set) var sentLines = 0
    /// The axis the finger moves along now.
    private(set) var axis = Axis.along
    /// The line move under way, step by step.
    private(set) var line: SpaceCursorLines.Move?
    /// The column line moves keep, from the first since the cursor last went along.
    private(set) var goal: Int?
    /// Characters a paragraph's wrapped row is taken to hold (`SpaceCursorLines`).
    let rowLength: Int
    /// Settings › Keyboard › Cursor speed's multiplier on the finger travel per character and
    /// per line (`SpaceCursorSpeed`); the dead zone and the axis lock stay as they are.
    let scale: CGFloat
    /// Finger travel per character at this speed.
    var characterPitch: CGFloat { Self.pointsPerCharacter * scale }
    /// Finger travel per line at this speed.
    var linePitch: CGFloat { Self.pointsPerLine * scale }
    /// The text's start (-1) or end (1), when a line move found the cursor there.
    private var lineEdge: Int?
    private var path: [TrackpadCursor.Sample]
    /// The finger's travel since the axis was last judged.
    private var segment = CGVector.zero
    /// The host's context when a step went past it, to tell an ignored step from an answer.
    private var probe: Probe?
    /// The host's context when the move on its way went.
    private var sentFrom: Probe?

    private struct Probe: Equatable {
        var before: String?
        var after: String?
        var direction: Int
        var vertical = false
    }

    init(x: CGFloat, y: CGFloat = 0, time: TimeInterval, rowLength: Int = 40, scale: CGFloat = 1) {
        // Half a character in: the first step either way takes half the pitch, as a finger
        // resting on the grid's line would make it twitch.
        let scale = scale > 0 ? scale : 1
        travel = Self.pointsPerCharacter * scale / 2
        self.scale = scale
        self.rowLength = max(1, rowLength)
        path = [TrackpadCursor.Sample(time: time, point: CGPoint(x: x, y: y))]
    }

    /// Characters the finger is ahead of the host: negative is left.
    var pending: Int {
        Int((travel / characterPitch).rounded(.down)) - sentCharacters
    }

    /// Lines the finger is ahead of the host: negative is up.
    var pendingLines: Int { lineLevel - sentLines }

    /// Something still to send: characters, lines, or the rest of a line move.
    var hasWork: Bool { pending != 0 || hasLineWork }

    /// Lines owed, or one under way.
    var hasLineWork: Bool { line != nil || pendingLines != 0 }

    /// The finger is at `x` at `time`, on the same height.
    mutating func move(toX x: CGFloat, at time: TimeInterval) {
        move(to: CGPoint(x: x, y: path.last!.point.y), at: time)
    }

    /// The finger is at `point` at `time`.
    mutating func move(to point: CGPoint, at time: TimeInterval) {
        let last = path.last!
        let sample = TrackpadCursor.Sample(time: time, point: point)
        path = time > last.time ? path.suffix(7) + [sample] : [sample]
        let gain = Self.gain(speed: TrackpadCursor.speed(along: path))
        let dx = point.x - last.point.x, dy = point.y - last.point.y
        switch axis {
        case .along: travel += dx * gain
        case .upDown: verticalTravel += dy * gain
        }
        segment.dx += dx
        segment.dy += dy
        if (segment.dx * segment.dx + segment.dy * segment.dy).squareRoot() >= Self.axisSegment {
            // The segment went along one axis `axisRatio` times as far as the other: that axis takes over,
            // with the segment's own travel along it.
            if axis == .along, abs(segment.dy) > Self.axisRatio * abs(segment.dx) {
                axis = .upDown
                verticalTravel += segment.dy
            } else if axis == .upDown, abs(segment.dx) > Self.axisRatio * abs(segment.dy) {
                axis = .along
                travel += segment.dx
            }
            segment = .zero
        }
        lineLevel = Self.lines(for: verticalTravel, from: lineLevel, pitch: linePitch)
    }

    /// A move is on its way to the host, sent less than `echoTimeout` before `time`.
    func isWaiting(at time: TimeInterval) -> Bool {
        inFlightSince.map { time - $0 < Self.echoTimeout } ?? false
    }

    /// The host changed, its context now `before` and `after`: an answer to the move on its way
    /// once that context differs from the one the move went from. A host may tell the keyboard
    /// twice of one move (the selection, then the text), or before it made it; neither of those
    /// lets a second move go.
    mutating func hostChanged(before: String?, after: String?) {
        guard let sent = sentFrom, sent.before == before, sent.after == after else {
            inFlightSince = nil
            return
        }
    }

    /// The UTF-16 offset to send the host now, given its context, or nil: nothing owed, or a move
    /// still on its way (unless `force`, the finger lifting, or `echoTimeout` passed). A line
    /// move's steps each need the host's answer to the last, so `force` never hurries one.
    mutating func takeMove(at time: TimeInterval, before: String?, after: String?, force: Bool = false) -> Int? {
        if isWaiting(at: time), !force || line != nil { return nil }
        if let probe {
            self.probe = nil
            // The host's context as it was before the step past it: the step was ignored, so
            // the cursor is at the text's start or end, and the travel past it goes.
            if before == probe.before, after == probe.after {
                if probe.vertical { reachedLineEdge(probe.direction) } else { dropTravel(past: probe.direction) }
            }
        } else if line != nil, let sent = sentFrom, inFlightSince != nil, sent.before == before, sent.after == after {
            // A line's step the host hasn't followed: give it longer, then let the line go.
            if let since = inFlightSince, time - since < Self.lineTimeout, !force { return nil }
            line = nil
            dropLines()
        }
        inFlightSince = nil
        if line != nil { return lineStep(at: time, before: before, after: after) }
        if pending != 0 { return alongStep(at: time, before: before, after: after) }
        if pendingLines != 0 {
            let direction = pendingLines < 0 ? -1 : 1
            guard before != nil || after != nil, lineEdge != direction else {
                // At the text's edge already, or a host that shares no context: nothing to go by.
                dropLines()
                return nil
            }
            sentLines += direction
            goal = goal ?? SpaceCursorLines.column(before: before ?? "", after: after ?? "", rowLength: rowLength)
            line = SpaceCursorLines.Move(direction: direction, goal: goal!)
            return lineStep(at: time, before: before, after: after)
        }
        return nil
    }

    private mutating func alongStep(at time: TimeInterval, before: String?, after: String?) -> Int? {
        let owed = pending
        let direction = owed < 0 ? -1 : 1
        let context = direction < 0 ? before : after
        var units = 0
        var characters = 0
        if let context {
            let shown = direction < 0 ? Array(context.reversed()) : Array(context)
            for character in shown.prefix(abs(owed)) {
                units += character.utf16.count
                characters += 1
            }
            if characters == 0 {
                // Nothing shown that way: a line break the host stops its context at, or the
                // text's edge. One unit finds out which.
                units = 1
                characters = 1
                self.probe = Probe(before: before, after: after, direction: direction)
            }
        } else {
            // A host that shares no context: units as characters.
            units = abs(owed)
            characters = abs(owed)
        }
        sentCharacters += direction * characters
        goal = nil
        lineEdge = nil
        return send(direction * units, at: time, before: before, after: after, direction: direction)
    }

    /// The line move's next step. A proxy can report nil for the empty side at a paragraph
    /// edge. Plan with an empty side, but keep the raw optionals for host acknowledgements.
    private mutating func lineStep(at time: TimeInterval, before: String?, after: String?) -> Int? {
        guard let move = line, before != nil || after != nil,
              let step = SpaceCursorLines.step(move, before: before ?? "", after: after ?? "", rowLength: rowLength),
              step.units != 0 else {
            line = nil
            return nil
        }
        line = step.next.map { SpaceCursorLines.Move(direction: move.direction, goal: move.goal, phase: $0) }
        if step.probe { probe = Probe(before: before, after: after, direction: move.direction, vertical: true) }
        lineEdge = nil
        return send(step.units, at: time, before: before, after: after, direction: move.direction)
    }

    private mutating func send(_ units: Int, at time: TimeInterval, before: String?, after: String?, direction: Int) -> Int {
        sentUnits += units
        inFlightSince = time
        sentFrom = Probe(before: before, after: after, direction: direction)
        return units
    }

    /// A line move's step over a line break was ignored: the cursor is at the text's start or
    /// end, where the line move already took it. More travel that way does nothing, and coming
    /// back moves at once.
    private mutating func reachedLineEdge(_ direction: Int) {
        line = nil
        sentUnits -= direction
        lineEdge = direction
        dropLines()
    }

    /// Forget the finger's travel up or down past the lines sent.
    private mutating func dropLines() {
        lineLevel = sentLines
        verticalTravel = Self.travel(forLines: sentLines, pitch: linePitch)
    }

    /// The cursor is at the text's edge `direction` way: forget the finger's travel past it.
    private mutating func dropTravel(past direction: Int) {
        sentCharacters -= direction
        sentUnits -= direction
        let cell = CGFloat(sentCharacters) + 0.5
        if direction < 0 {
            travel = max(travel, cell * characterPitch)
        } else {
            travel = min(travel, cell * characterPitch)
        }
    }
}
