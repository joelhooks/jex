import UIKit
import XCTest
@testable import HEX

/// Jex: renders the emoji panel and the letter page on two layouts (an iPhone and the
/// Duo, each posture and way up), dark, for checking the panel's spacing by eye. Opt-in: set
/// HEX_RENDER_DIR (TEST_RUNNER_HEX_RENDER_DIR through xcodebuild) to a directory, and each case
/// is written there as `emoji-<name>.png` and `letters-<name>.png` (3x), with the panel's
/// geometry printed as `EMOJI_GEOMETRY` lines.
@MainActor
final class EmojiPanelRenderTests: XCTestCase {
    struct Case {
        let name: String
        let width: CGFloat
        let orientation: KeyboardOrientation
        let posture: KeyboardPosture
        let windowInset: CGFloat
        let horizontalInset: CGFloat
    }

    /// The keyboard views iOS gives: an iPhone 402 pt upright and 874 pt turned (62 pt safe
    /// area each side), and the Duo's (`KeyboardLayoutTests.duoLayouts`).
    static let cases: [Case] = [
        Case(name: "iphone-portrait-402", width: 402, orientation: .portrait, posture: .phone, windowInset: 0, horizontalInset: 0),
        Case(name: "iphone-landscape-874", width: 874, orientation: .landscape, posture: .phone, windowInset: 0, horizontalInset: 62),
        Case(name: "duo-folded-portrait-452", width: 452, orientation: .portrait, posture: .cover, windowInset: 7, horizontalInset: 0),
        Case(name: "duo-folded-landscape-528", width: 528, orientation: .landscape, posture: .cover, windowInset: 75, horizontalInset: 0),
        Case(name: "duo-unfolded-tall-655", width: 655, orientation: .portrait, posture: .unfoldedTall, windowInset: 7, horizontalInset: 0),
        Case(name: "duo-unfolded-wide-801", width: 801, orientation: .portrait, posture: .unfoldedWide, windowInset: 75, horizontalInset: 0),
    ]

    static func engine(for c: Case) -> FullKeyboardEngine {
        let engine = FullKeyboardEngine(target: FixtureTextTarget(), autocorrect: AutocorrectEngine())
        engine.width = c.width
        engine.orientation = c.orientation
        engine.posture = c.posture
        engine.windowInset = c.windowInset
        engine.horizontalInset = c.horizontalInset
        engine.showsEmoji = true
        engine.configureForField()
        engine.rebuildLayout()
        return engine
    }

    /// The panel as `FullKeyboardView.layoutEmoji` sets it up over `engine`'s layout, ABC where
    /// the settings' default puts it.
    static func panel(for engine: FullKeyboardEngine, defaults: UserDefaults) throws -> EmojiPanelView {
        let library = try XCTUnwrap(EmojiLibrary.load(language: "en", bundle: Bundle(for: FullKeyboardView.self)))
        let panel = EmojiPanelView(library: library, usage: EmojiUsageStore(defaults: defaults))
        let layout = engine.layout
        panel.palette = FullKeyboardPalette(isDark: true)
        panel.overrideUserInterfaceStyle = .dark
        panel.frame = CGRect(x: 0, y: 0, width: layout.width, height: layout.totalHeight)
        panel.metrics = layout.metrics
        panel.horizontalInset = layout.horizontalInset
        panel.emojiKeyFrame = FullKeyboardSettings(defaults: defaults).emojiLettersUnderEmojiKey ? layout.key(.emoji)?.frame : nil
        panel.fill(before: "Congrats on the launch, pizza tonight? ")
        return panel
    }

    func testRenderEmojiPanelOnEveryPosture() throws {
        guard let dir = ProcessInfo.processInfo.environment["HEX_RENDER_DIR"] else {
            throw XCTSkip("set HEX_RENDER_DIR to render")
        }
        let suite = "EmojiPanelRenderTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backdrop = UIColor(red: 23 / 255, green: 24 / 255, blue: 26 / 255, alpha: 1)
        for c in Self.cases {
            let engine = Self.engine(for: c)
            let size = CGSize(width: c.width, height: engine.layout.totalHeight)
            let panel = try Self.panel(for: engine, defaults: defaults)
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.overrideUserInterfaceStyle = .dark
            window.backgroundColor = backdrop
            window.addSubview(panel)
            window.isHidden = false
            panel.setNeedsLayout()
            panel.layoutIfNeeded()
            panel.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            print("EMOJI_GEOMETRY \(c.name) \(Self.describe(panel))")

            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            let emoji = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                backdrop.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                panel.layer.render(in: context.cgContext)
            }
            try emoji.write(to: URL(fileURLWithPath: dir).appendingPathComponent("emoji-\(c.name).png"))
            window.isHidden = true

            let plane = KeyboardKeyPlaneView(engine: engine)
            plane.palette = FullKeyboardPalette(isDark: true)
            plane.overrideUserInterfaceStyle = .dark
            plane.spaceLabel = KeyboardLanguage.english.shortName
            plane.frame = CGRect(origin: .zero, size: size)
            let letters = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
                backdrop.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                plane.draw(plane.bounds)
            }
            try letters.write(to: URL(fileURLWithPath: dir).appendingPathComponent("letters-\(c.name).png"))
        }
    }

    /// The panel's parts, in its coordinates: the bar's keys and categories, the grid and the
    /// first cells.
    static func describe(_ panel: EmojiPanelView) -> String {
        func f(_ r: CGRect) -> String { String(format: "[%.1f %.1f %.1f %.1f]", r.minX, r.minY, r.width, r.height) }
        var parts: [String] = ["panel=\(f(panel.bounds))", "inset=\(panel.horizontalInset)"]
        for view in panel.subviews {
            let label = view.accessibilityLabel ?? String(describing: type(of: view))
            parts.append("\(label)=\(f(view.frame))")
            if let bar = view as? EmojiCategoryBar {
                let icons = bar.subviews.compactMap { $0 as? UIButton }.map { f($0.frame) }
                parts.append("categories=\(icons.joined(separator: ","))")
            }
            if let grid = view as? UICollectionView {
                let cells = grid.visibleCells.map { $0.frame }.sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }
                parts.append("cells=\(cells.count) first=\(cells.prefix(10).map(f).joined(separator: ","))")
            }
        }
        return parts.joined(separator: " ")
    }
}
