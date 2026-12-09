import UIKit
import XCTest
@testable import HEX

/// Jex: renders the dark key plane with Gboard-style hints (`KeyboardHints`) on an iPhone and in
/// each foldable posture, for visually inspecting hint placement. Opt-in: set HEX_RENDER_DIR
/// (TEST_RUNNER_HEX_RENDER_DIR through xcodebuild) to a directory, and each posture is written
/// there as a 3x PNG.
@MainActor
final class KeyboardHintRenderTests: XCTestCase {
    func testRenderHintsOnEveryPosture() throws {
        guard let dir = ProcessInfo.processInfo.environment["HEX_RENDER_DIR"] else {
            throw XCTSkip("set HEX_RENDER_DIR to render")
        }
        let cases: [(String, CGFloat, KeyboardPosture, CGFloat)] = [
            ("iphone-402", 402, .phone, 0),
            ("iphone-440", 440, .phone, 0),
            ("duo-cover-466", 466, .cover, 0),
            ("duo-unfolded-tall-669", 669, .unfoldedTall, 0),
            ("duo-unfolded-wide-951", 951, .unfoldedWide, 0),
        ]
        for (name, width, posture, inset) in cases {
            let target = FixtureTextTarget()
            let engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine())
            engine.width = width
            engine.posture = posture
            engine.windowInset = inset
            engine.configureForField()
            engine.rebuildLayout()
            let letters = engine.layout.keys.filter { (0...2).contains($0.row) && $0.character?.first?.isLetter == true }
            XCTAssertFalse(letters.isEmpty, name)
            XCTAssertTrue(letters.allSatisfy { $0.hint != nil }, "\(name): every letter key has its hint")
            let plane = KeyboardKeyPlaneView(engine: engine)
            plane.palette = FullKeyboardPalette(isDark: true)
            plane.overrideUserInterfaceStyle = .dark
            // As `FullKeyboardView.refreshSpaceLabel` sets it with one language and no Full Access.
            plane.spaceLabel = KeyboardLanguage.english.shortName
            let size = CGSize(width: width, height: engine.layout.totalHeight)
            plane.frame = CGRect(origin: .zero, size: size)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let png = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                UIColor(red: 23 / 255, green: 24 / 255, blue: 26 / 255, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
                plane.draw(plane.bounds)
            }
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }
}
