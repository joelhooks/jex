import UIKit
import XCTest
@testable import HEX

/// Jex's Gboard key hints (`KeyboardHints`).
extension FullKeyboardEngineTests {
    private func withHints() {
        KeyboardHints.isEnabled = true
        engine.rebuildLayout()
    }

    func testIPhoneLettersCarryGboardHints() {
        withHints()
        let hints = { (row: Int) in
            self.engine.layout.keys.filter { $0.row == row && $0.character != nil }
                .sorted { $0.frame.minX < $1.frame.minX }
                .compactMap(\.hint).joined(separator: " ")
        }
        XCTAssertEqual(hints(0), "1 2 3 4 5 6 7 8 9 0")
        XCTAssertEqual(hints(1), "@ # $ % & - ( ) :")
        XCTAssertEqual(hints(2), "\" ' , . ! ? /")
        tap(.layerSwitch(.numbers))
        XCTAssertTrue(engine.layout.keys.allSatisfy { $0.hint == nil }, "the 123 page keeps none")
        tap(.layerSwitch(.letters))
        engine.language = .polish
        XCTAssertTrue(engine.layout.keys.allSatisfy { $0.hint == nil }, "English only: Polish keeps Apple's long presses")
    }

    /// Held, a key opens on its hint under the finger: let go in place and it types the hint as
    /// a typed character (a mark after a word ends it, as typing it does); its own letter and
    /// accents follow.
    func testHoldingAKeyTypesItsHint() {
        withHints()
        down(1, .character("q"))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 1), "q holds no accents but has its hint")
        XCTAssertEqual(engine.activeAccentMenu?.options.first, "1")
        XCTAssertEqual(engine.activeAccentMenu?.selectedOption, "1")
        XCTAssertEqual(Set(engine.activeAccentMenu?.options ?? []), ["1", "q"])
        up(1, .character("q"))
        XCTAssertEqual(target.text, "1")

        down(2, .character("e"))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 2))
        let menu = try! XCTUnwrap(engine.activeAccentMenu)
        XCTAssertEqual(menu.selectedOption, "3")
        XCTAssertTrue(menu.options.contains("é"), "e's accents stay in the callout")
        let cell = menu.cellFrames[menu.options.firstIndex(of: "é")!]
        engine.touchMoved(id: 2, to: CGPoint(x: cell.midX, y: cell.midY))
        engine.touchEnded(id: 2, at: CGPoint(x: cell.midX, y: cell.midY))
        XCTAssertEqual(target.text, "1é")

        type(" hi")
        down(3, .character("n"))
        XCTAssertTrue(engine.openAccentMenuIfEligible(forTouch: 3))
        XCTAssertEqual(engine.activeAccentMenu?.selectedOption, "?")
        up(3, .character("n"))
        XCTAssertEqual(target.text, "1é hi?")
    }
}
