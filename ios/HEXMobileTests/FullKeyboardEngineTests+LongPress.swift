import UIKit
import XCTest
@testable import HEX

/// Settings › Keyboard › Long-press delay: a held key's accents open after the chosen delay,
/// not before, on the keys' own hold timer.
extension FullKeyboardEngineTests {
    func testLongPressDelayIsAStoredChoiceWith360ByDefault() {
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertEqual(settings.longPressDelay, .ms360)
        XCTAssertEqual(LongPressDelay.allCases.map(\.rawValue), [250, 300, 360, 500])
        XCTAssertEqual(LongPressDelay.standard.seconds, FullKeyboardEngine.accentHoldDelay, accuracy: 0.0001)
        XCTAssertEqual(engine.longPressDelay, FullKeyboardEngine.accentHoldDelay, accuracy: 0.0001)
        settings.longPressDelay = .ms250
        XCTAssertEqual(settings.longPressDelay, .ms250)
        defaults.set(275, forKey: "settings.keyboardLongPressDelay")
        XCTAssertEqual(settings.longPressDelay, .ms360, "not one of the choices: the default")
    }

    func testAHeldKeysAccentsOpenAfterTheLongPressDelay() throws {
        for delay in LongPressDelay.allCases {
            engine.longPressDelay = delay.seconds
            let plane = KeyboardKeyPlaneView(engine: engine)
            let key = try XCTUnwrap(engine.layout.key(.character("e")))
            let centre = CGPoint(x: key.frame.midX, y: key.frame.midY)
            plane.began(id: 70, sample: TypingLogTouchSample(point: centre, timestamp: CACurrentMediaTime()))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: delay.seconds - 0.08))
            XCTAssertNil(engine.activeAccentMenu, "\(delay.rawValue) ms: 80 ms before, still closed")
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            XCTAssertNotNil(engine.activeAccentMenu, "\(delay.rawValue) ms: open just after")
            plane.cancelAllTouches()
            XCTAssertNil(engine.activeAccentMenu)
        }
    }
}
