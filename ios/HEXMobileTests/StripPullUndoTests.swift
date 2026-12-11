import UIKit
import XCTest
@testable import HEX

/// Settings › Labs › Pull down to undo autocorrect: what counts as a pull, the switch's default,
/// and that a pull takes the strip's revert path with its guards.
@MainActor
final class StripPullUndoTests: XCTestCase {
    func testOnlyALongSteepDownwardPullCounts() {
        XCTAssertTrue(StripPullUndo.isPull(translation: CGPoint(x: 0, y: 40)))
        XCTAssertTrue(StripPullUndo.isPull(translation: CGPoint(x: -15, y: 60)))
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 0, y: 30)), "too short: a brush")
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 0, y: -60)), "upward")
        XCTAssertFalse(StripPullUndo.isPull(translation: CGPoint(x: 40, y: 50)), "too sideways")
        XCTAssertFalse(StripPullUndo.isPull(translation: .zero), "a tap")
    }

    func testAPanBeginsOnlyMovingSteeplyDown() {
        XCTAssertTrue(StripPullUndo.mayBegin(translation: CGPoint(x: 2, y: 10)))
        XCTAssertFalse(StripPullUndo.mayBegin(translation: CGPoint(x: 10, y: 2)), "a sideways slide over the words")
        XCTAssertFalse(StripPullUndo.mayBegin(translation: CGPoint(x: 0, y: -10)), "upward")
        XCTAssertFalse(StripPullUndo.mayBegin(translation: .zero))
    }

    func testTheLabIsOffByDefaultAndPersists() throws {
        let suite = "StripPullUndoTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.pullDownToUndoAutocorrect)
        XCTAssertFalse(FullKeyboardSettings(defaults: nil).pullDownToUndoAutocorrect, "without the App Group")
        settings.pullDownToUndoAutocorrect = true
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).pullDownToUndoAutocorrect)
        XCTAssertEqual(defaults.object(forKey: "experiments.pullDownToUndoAutocorrect") as? Bool, true)
    }

    func testTheStripRecognizerIsOffUntilTheLabTurnsItOn() throws {
        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        let pan = try XCTUnwrap(strip.gestureRecognizers?.first { $0 is UIPanGestureRecognizer })
        XCTAssertFalse(pan.isEnabled)
        strip.pullUndoEnabled = true
        XCTAssertTrue(pan.isEnabled)
        strip.pullUndoEnabled = false
        XCTAssertFalse(pan.isEnabled)
    }
}

extension FullKeyboardEngineTests {
    /// "teh " autocorrects to "the "; delete takes the space and the strip offers "teh" back.
    private func offerRevert() {
        type("teh ")
        XCTAssertEqual(target.text, "the ")
        tap(.delete)
        XCTAssertEqual(engine.suggestions.first?.kind, .revert)
    }

    func testAPullTakesTheStripsRevertAndSpaceKeepsIt() {
        offerRevert()
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "teh", "what was typed, as a tap on the revert puts back")
        XCTAssertNotEqual(engine.suggestions.first?.kind, .revert)
        tap(.space)
        XCTAssertEqual(target.text, "teh ", "space keeps it")
        XCTAssertFalse(engine.undoCorrectionFromPull(), "nothing left to undo")
        XCTAssertEqual(target.text, "teh ")
    }

    func testImmediatePullRestoresTheWordAndKeepsTheSpace() {
        type("teh ")
        XCTAssertEqual(target.text, "the ")
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "teh ")
        XCTAssertFalse(engine.undoCorrectionFromPull())
        type("cat ")
        XCTAssertEqual(target.text, "teh cat ")
    }

    func testImmediatePullRejectsAnUnrelatedWordOrChangedHostText() {
        type("cat ")
        XCTAssertFalse(engine.undoCorrectionFromPull())
        type("teh ")
        target.insertText("x")
        XCTAssertFalse(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "cat the x")
    }

    func testAPullDoesNothingOnceTheTextMovedOn() {
        offerRevert()
        target.insertText("!")
        now += 5
        XCTAssertFalse(engine.undoCorrectionFromPull(), "the host's text no longer ends in the correction")
        XCTAssertEqual(target.text, "the!")
    }

    func testAPullDoesNothingInAFieldThatTakesTextAsTyped() {
        offerRevert()
        target.isSecureTextEntry = true
        XCTAssertFalse(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "the")
    }

    func testAPullDoesNothingWhileASwipeIsUnderWay() {
        offerRevert()
        engine.isSwiping = true
        XCTAssertFalse(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "the")
    }

    func testAPullInIncognitoStillUndoes() {
        engine.incognito = true
        offerRevert()
        XCTAssertTrue(engine.undoCorrectionFromPull())
        XCTAssertEqual(target.text, "teh")
    }
}
