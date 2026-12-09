import UIKit
import XCTest
@testable import HEX

extension FullKeyboardEngineTests {
    /// A word taught by tapping reaches Swipe typing: "zorblax", which no dictionary or model
    /// has, typed key by key and kept from the strip's quoted chip twice (the keep that makes
    /// it a learned word), then swiped, types itself.
    func testASwipeTypesAWordYouTaughtByTapping() throws {
        let (before, beforePlane) = try swipeKeyboard()
        swipe("zorblax", on: beforePlane)
        XCTAssertNotEqual(before.text, "zorblax", "not a word Swipe typing knows yet")

        let (field, plane) = try swipeKeyboard()
        let keys = plane.engine
        for _ in 0..<2 {
            for ch in "zorblax" { tap(.character(String(ch)), on: plane) }
            let keep = try XCTUnwrap(keys.suggestions.first { $0.kind == .keepLiteral }, "the quoted chip")
            XCTAssertEqual(keep.replacement, "zorblax")
            keys.acceptSuggestion(keep)
            tap(.space, on: plane)
        }
        XCTAssertTrue(keys.autocorrect.learnedWords.contains("zorblax"), "two keeps learn the word")
        XCTAssertEqual(field.text, "zorblax zorblax ")

        swipe("zorblax", on: plane)
        XCTAssertEqual(field.text, "zorblax zorblax zorblax")
    }
}
