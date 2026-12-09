import UIKit

/// The space bar held moves the cursor. By default as Jex's `SpaceCursor` does: a character per
/// fixed distance along, a line per fixed distance up or down, one move at a time to the host. With Settings › Labs › 2D
/// trackpad (`trackpad2D`), as Apple's moves it (`TrackpadCursor`): through the text in two
/// dimensions, faster the faster the finger.
@MainActor
extension FullKeyboardEngine {
    /// Whether the space bar's trackpad is moving the cursor now.
    var isTrackpadActive: Bool {
        touches.values.contains(where: \.isTrackpad)
    }

    /// The space bar held `trackpadHoldDelay` without sliding: the trackpad starts where the
    /// finger is, as Apple's does, so letting go types no space (a press held to move the
    /// cursor used to type one beside the space already there).
    func holdSpace(forTouch id: Int) {
        guard var touch = touches[id], touch.key.kind == .space, !touch.committed, !touch.isTrackpad, !touch.isLanguageSwipe,
              hypot(touch.point.x - touch.startPoint.x, touch.point.y - touch.startPoint.y) <= Self.trackpadActivationDistance else { return }
        startTrackpad(&touch, id: id, hold: true, time: nil)
    }

    /// A space bar touch moved to `point`: true once it's the keys' to keep (a language swipe,
    /// or the trackpad moving the cursor), false while it may still be a tap. Only the hold
    /// starts the trackpad, as on Apple's: a quick tap that drifted 10 pt or more used to start
    /// it with one language and type no space (TestFlight build 56, iPhone Duo), where Apple's
    /// types one (iOS 27.2: taps of 60 to 150 ms sliding 8 to 24 pt, slides of 40 pt in 150 ms).
    func moveSpaceBar(_ touch: inout ActiveTouch, id: Int, to point: CGPoint, time: TimeInterval?) -> Bool {
        if touch.isLanguageSwipe { return true }
        if !touch.isTrackpad, !touch.committed, switchesLanguage, abs(point.x - touch.startPoint.x) >= Self.trackpadActivationDistance {
            touch.isLanguageSwipe = true
            return true
        }
        guard touch.isTrackpad else { return false }
        if var cursor = touch.spaceCursor {
            let now = time ?? clock()
            cursor.move(to: point, at: now)
            touch.spaceCursor = cursor
            sendSpaceCursor(&touch, at: now)
            return true
        }
        let offset = trackpadStep(&touch, to: point, time: time ?? clock())
        moveCursor(&touch, id: id, by: offset)
        return true
    }

    private func startTrackpad(_ touch: inout ActiveTouch, id: Int, hold: Bool, time: TimeInterval?) {
        // A held space moves the cursor: the run it would have followed is in the field already.
        commitHangulComposition()
        let startTime = time ?? clock()
        touch.isTrackpad = true
        if trackpad2D {
            touch.trackpadPath = [TrackpadCursor.Sample(time: startTime, point: touch.point)]
            touch.trackpad = TrackpadCursor.State(
                before: target.documentContextBeforeInput,
                after: target.documentContextAfterInput,
                hasText: target.hasText,
                hapticsEnabled: trackpadSelectionState.hapticsEnabled,
                wrapWidth: TrackpadCursor.wrapWidth(forWidth: width),
                lineHeight: Self.trackpadFont().lineHeight,
                width: Self.trackpadWidth
            )
        } else {
            touch.spaceCursor = SpaceCursor(
                x: touch.point.x, y: touch.point.y, time: startTime,
                rowLength: Self.spaceCursorRowLength(forWidth: width),
                scale: spaceCursorSpeed.scale
            )
        }
        trackpadUpdated(touch, id: id, started: true)
        var fields = [TypingLogField("id", .int(id))]
        if hold { fields.append(TypingLogField("hold", .bool(true))) }
        typingLog?.ui("trackpad_start", fields)
        trackpadSelectionState.onHaptic?(TrackpadHapticEvent(kind: .latch, timestamp: startTime))
        onChange?()
    }

    /// The finger moved to `point` at `time`: the UTF-16 offset to move the cursor by. The
    /// finger's speed sets how far the point goes (`TrackpadCursor.gain(speed:)`); with no time
    /// between moves (a test's clock) it goes as far as the finger.
    private func trackpadStep(_ touch: inout ActiveTouch, to point: CGPoint, time: TimeInterval) -> Int {
        let last = touch.trackpadPath.last ?? TrackpadCursor.Sample(time: time, point: point)
        let sample = TrackpadCursor.Sample(time: time, point: point)
        touch.trackpadPath = time > last.time ? touch.trackpadPath.suffix(7) + [sample] : [sample]
        guard var state = touch.trackpad else { return 0 }
        state.setBoundaryHapticsEnabled(trackpadSelectionState.hapticsEnabled)
        var preOffset = 0
        if state.nearsEdge, catchUp(&state) { preOffset = state.settle(at: time) }
        let gain = TrackpadCursor.gain(speed: TrackpadCursor.speed(along: touch.trackpadPath))
        let dx = point.x - last.point.x, dy = point.y - last.point.y
        let vertical = touch.trackpadPath.count > 1 ? TrackpadCursor.isVertical(touch.trackpadPath) : abs(dy) > abs(dx)
        var offset = preOffset + state.move(by: CGVector(dx: dx * gain, dy: dy * gain), at: time, vertical: vertical)
        if state.nearsEdge, catchUp(&state) { offset += state.settle(at: time) }
        let events = state.drainHapticEvents()
        touch.trackpad = state
        if !events.isEmpty {
            for event in events {
                trackpadSelectionState.onHaptic?(event)
            }
        } else if trackpadSelectionState.hapticsEnabled, dx != 0 || dy != 0 {
            trackpadSelectionState.onMovementKeepWarm?(time)
        }
        return offset
    }

    /// Adds what the field shows beyond the trackpad's copy of the text, if it does.
    private func catchUp(_ state: inout TrackpadCursor.State) -> Bool {
        state.catchUp(before: target.documentContextBeforeInput, after: target.documentContextAfterInput, width: Self.trackpadWidth)
    }

    /// The field changed: while the trackpad is on that's mostly the host following its moves.
    /// It may show more of the text, or that the cursor is at the text's start or a line's end,
    /// so the cursor goes where the point is once more.
    func trackpadFieldChanged() {
        guard trackpadSelectionState.session == nil else { return }
        guard let (id, found) = touches.first(where: { $0.value.isTrackpad }), var state = found.trackpad else { return }
        var touch = found
        if state.nearsEdge { _ = catchUp(&state) }
        let offset = state.settle(at: clock())
        touch.trackpad = state
        moveCursor(&touch, id: id, by: offset)
    }

    /// The trackpad finger lifts: the cursor goes where the point is, among the rows known.
    /// `movingCursor` false settles the state without moving the host: the two-thumb
    /// selection has taken over the anchor the host should stay on.
    func liftTrackpad(_ touch: inout ActiveTouch, movingCursor: Bool = true) {
        if touch.spaceCursor != nil {
            liftSpaceCursor(&touch, movingCursor: movingCursor)
            return
        }
        guard var state = touch.trackpad else { return }
        let offset = state.settle(at: clock(), lifting: true)
        touch.trackpad = state
        guard movingCursor else { return }
        log(&touch, offset)
        if offset != 0 { trackpadMovedCursor(by: offset) }
    }

    private func moveCursor(_ touch: inout ActiveTouch, id: Int, by offset: Int) {
        log(&touch, offset)
        trackpadUpdated(touch, id: id)
        if offset != 0 { trackpadMovedCursor(by: offset) }
    }

    private func log(_ touch: inout ActiveTouch, _ offset: Int) {
        guard offset != 0 else { return }
        touch.trackpadOffset += offset
        typingLog?.edit("cursor", [TypingLogField("offset", .int(offset))])
    }

    // MARK: - Jex's space-bar cursor (`SpaceCursor`)

    /// Sends the host what the finger owes it, unless a move is still on its way: one in flight
    /// at most, so each lands from where the last one put the cursor.
    private func sendSpaceCursor(_ touch: inout ActiveTouch, at time: TimeInterval, force: Bool = false) {
        guard var cursor = touch.spaceCursor, cursor.hasWork,
              force || !cursor.isWaiting(at: time) else { return }
        let offset = cursor.takeMove(
            at: time,
            before: target.documentContextBeforeInput,
            after: target.documentContextAfterInput,
            force: force
        )
        touch.spaceCursor = cursor
        touch.trackpadOffset = cursor.sentUnits
        guard let offset else { return }
        spaceCursorMoved(by: offset)
    }

    /// `trackpadMovedCursor` for one step: what the keys knew of the text by the old cursor no
    /// longer holds. No suggestions or capitals worked out, and nothing logged, per step: once
    /// the finger lifts (`liftSpaceCursor`).
    private func spaceCursorMoved(by offset: Int) {
        commitHangulComposition()
        forgetTypingContext()
        tokenTaps.removeAll()
        finishedWord = nil
        retroactiveRepair.cursorMoved()
        adaptiveTouch?.forget()
        suggestionSpaceBefore = nil
        target.adjustTextPosition(byCharacterOffset: offset)
    }

    /// The host changed while the space bar moves the cursor: its answer to the last move, so
    /// the next can go. True when that's what it was.
    func spaceCursorHostChanged() -> Bool {
        guard let (id, found) = touches.first(where: { $0.value.spaceCursor != nil }) else { return liftedSpaceCursorHostChanged() }
        var touch = found
        touch.spaceCursor?.hostChanged(before: target.documentContextBeforeInput, after: target.documentContextAfterInput)
        sendSpaceCursor(&touch, at: clock())
        touches[id] = touch
        return true
    }

    /// A second thumb lands while Jex's space bar moves the cursor: the cursor goes where the
    /// finger has it, and the selection starts from the text around it, as the 2D trackpad's.
    func spaceCursorSelectionBase(_ touch: inout ActiveTouch, id: Int) -> TrackpadCursor.State? {
        guard touch.spaceCursor != nil else { return nil }
        sendSpaceCursor(&touch, at: clock(), force: true)
        touch.spaceCursor = nil
        touches[id] = touch
        return TrackpadCursor.State(
            before: target.documentContextBeforeInput,
            after: target.documentContextAfterInput,
            hasText: target.hasText,
            hapticsEnabled: trackpadSelectionState.hapticsEnabled,
            wrapWidth: TrackpadCursor.wrapWidth(forWidth: width),
            lineHeight: Self.trackpadFont().lineHeight,
            width: Self.trackpadWidth
        )
    }

    private func liftSpaceCursor(_ touch: inout ActiveTouch, movingCursor: Bool) {
        if movingCursor {
            sendSpaceCursor(&touch, at: clock(), force: true)
            // A line move goes a step per answer from the host: the rest follows them.
            if let cursor = touch.spaceCursor, cursor.hasLineWork { liftedSpaceCursor = cursor }
        }
        touch.spaceCursor = nil
        if touch.trackpadOffset != 0 {
            typingLog?.edit("cursor", [TypingLogField("offset", .int(touch.trackpadOffset))])
        }
        autocorrect.hostDidChange(beforeInput: typingContext)
        refreshAutoCapitalization()
        refreshSuggestions()
    }

    /// The host answered a move the lifted finger's line move sent: the next step goes, and
    /// once there's none, the keys catch up with where the cursor is.
    private func liftedSpaceCursorHostChanged() -> Bool {
        guard var cursor = liftedSpaceCursor else { return false }
        let before = target.documentContextBeforeInput, after = target.documentContextAfterInput
        cursor.hostChanged(before: before, after: after)
        let offset = cursor.isWaiting(at: clock()) ? nil : cursor.takeMove(at: clock(), before: before, after: after, force: true)
        if let offset {
            spaceCursorMoved(by: offset)
            if offset != 0 { typingLog?.edit("cursor", [TypingLogField("offset", .int(offset))]) }
        }
        guard cursor.hasLineWork || cursor.isWaiting(at: clock()) else {
            liftedSpaceCursor = nil
            autocorrect.hostDidChange(beforeInput: typingContext)
            refreshAutoCapitalization()
            refreshSuggestions()
            return true
        }
        liftedSpaceCursor = cursor
        return true
    }

    /// Characters a wrapped row of body text is taken to hold: what a line up or down inside a
    /// long paragraph moves (`SpaceCursorLines`). A guess; the host's real wrap can't be seen.
    static func spaceCursorRowLength(forWidth width: CGFloat) -> Int {
        let font = trackpadFont()
        let sample = "the quick brown fox jumps over the lazy dog, then naps in the warm sun." as NSString
        let average = sample.size(withAttributes: [.font: font]).width / CGFloat(sample.length)
        return max(12, Int(((max(width, 200) - spaceCursorFieldInset) / max(average, 1)).rounded()))
    }

    /// The width a field's wrapped text loses to the keyboard's width. A Messages field's text
    /// is about 132 pt narrower than the keyboard (34 characters a row on a 402 pt phone), a
    /// full-width Notes or Mail field's about 42 (47 characters). A row of `n` characters lands
    /// a line up or down on the next row in `n` of a row's columns when the field's rows are
    /// longer, and `2R - n` of `R` when they're shorter, so the middle that does as well in
    /// both (about 80%) is their harmonic mean, 94 pt less than the keyboard: 40 characters.
    static let spaceCursorFieldInset: CGFloat = 94

    private static var trackpadWidths: (font: UIFont, widths: [Character: CGFloat]) = (.systemFont(ofSize: 17), [:])

    /// Body text, as most fields show it (17 pt, larger with Dynamic Type): the font the
    /// trackpad measures characters in (`trackpadWidth`).
    static func trackpadFont() -> UIFont {
        let font = UIFont.preferredFont(forTextStyle: .body)
        if font != trackpadWidths.font { trackpadWidths = (font, [:]) }
        return font
    }

    /// A character's width in `trackpadFont()`, measured once.
    static func trackpadWidth(_ character: Character) -> CGFloat {
        if let width = trackpadWidths.widths[character] { return width }
        let width = character.isNewline ? 0 : (String(character) as NSString).size(withAttributes: [.font: trackpadWidths.font]).width
        trackpadWidths.widths[character] = width
        return width
    }
}
