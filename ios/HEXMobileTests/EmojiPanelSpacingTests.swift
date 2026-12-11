import UIKit
import XCTest
@testable import HEX

/// Jex: the emoji page's spacing across phone widths, orientations and postures
/// with the keyboard's default settings. ABC stood under the emoji key, which on Jex's bottom row is the second
/// key, so the bar started one key in from the edge, nothing stood under 123, and the
/// categories were squeezed off-centre between ABC and delete.
@MainActor
final class EmojiPanelSpacingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "EmojiPanelSpacingTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private struct Case {
        let name: String
        let width: CGFloat
        let orientation: KeyboardOrientation
        let posture: KeyboardPosture
        let windowInset: CGFloat
    }

    /// The keyboard views iOS gives on an iPhone (402 pt upright, 874 turned) and on the Duo
    /// (`KeyboardLayoutTests.duoLayouts`): folded either way up, unfolded turned and upright.
    private let cases: [Case] = [
        Case(name: "iPhone portrait", width: 402, orientation: .portrait, posture: .phone, windowInset: 0),
        Case(name: "iPhone landscape", width: 874, orientation: .landscape, posture: .phone, windowInset: 0),
        Case(name: "Duo folded", width: 452, orientation: .portrait, posture: .cover, windowInset: 7),
        Case(name: "Duo folded landscape", width: 528, orientation: .landscape, posture: .cover, windowInset: 75),
        Case(name: "Duo unfolded tall", width: 655, orientation: .portrait, posture: .unfoldedTall, windowInset: 7),
        Case(name: "Duo unfolded wide", width: 801, orientation: .portrait, posture: .unfoldedWide, windowInset: 75),
    ]

    /// The panel as the keyboard opens it, with the settings' defaults.
    private func openPanel(_ c: Case) throws -> (FullKeyboardView, EmojiPanelView) {
        let view = FullKeyboardView(model: KeyboardViewModel(), target: FixtureTextTarget())
        view.emojiOverride = true
        view.emojiLettersUnderEmojiKeyOverride = FullKeyboardSettings(defaults: defaults).emojiLettersUnderEmojiKey
        view.makeEmojiUsage = { EmojiUsageStore(defaults: self.defaults) }
        view.orientationOverride = c.orientation
        // No window, so the view keeps the posture set here (it reads it from its window's screen).
        view.engine.posture = c.posture
        view.engine.windowInset = c.windowInset
        let height = KeyboardLayout.height(for: c.orientation, posture: c.posture, phoneSize: .regular, pad: nil, numberRow: false)
        view.frame = CGRect(x: 0, y: 0, width: c.width, height: height)
        view.layoutIfNeeded()
        view.debugOpenEmoji()
        view.layoutIfNeeded()
        let panel = try XCTUnwrap(view.emojiPanel, c.name)
        panel.layoutIfNeeded()
        return (view, panel)
    }

    func testDefaultKeepsABCAtTheBarsLeadingEnd() {
        XCTAssertFalse(FullKeyboardSettings(defaults: defaults).emojiLettersUnderEmojiKey)
    }

    /// The bar: ABC as far in from the leading edge as delete is from the trailing one, and as
    /// the search button and the grid's first emoji; the categories in equal slots, centred
    /// between ABC and delete.
    func testBarIsEvenOnEveryPhoneAndPosture() throws {
        for c in cases {
            let (_, panel) = try openPanel(c)
            let letters = try XCTUnwrap(panel.subviews.first { $0.accessibilityLabel == String(localized: "Letters") }, c.name).frame
            let delete = try XCTUnwrap(panel.subviews.first { $0.accessibilityLabel == String(localized: "Delete") }, c.name).frame
            let search = try XCTUnwrap(panel.subviews.first { $0.accessibilityLabel == String(localized: "Search emoji") }, c.name).frame
            let bar = try XCTUnwrap(panel.subviews.compactMap { $0 as? EmojiCategoryBar }.first, c.name)
            let inset = panel.horizontalInset
            let leading = letters.minX - inset
            let trailing = panel.bounds.width - inset - delete.maxX
            XCTAssertEqual(leading, trailing, accuracy: 1, "\(c.name): ABC \(leading) pt in, delete \(trailing) pt in")
            XCTAssertEqual(letters.minX, search.minX, accuracy: 1, "\(c.name): ABC lines up with the search button")
            XCTAssertEqual(bar.frame.minX - letters.maxX, delete.minX - bar.frame.maxX, accuracy: 1, "\(c.name): the categories centre between ABC and delete")
            let slots = bar.subviews.compactMap { $0 as? UIButton }.map(\.frame)
            XCTAssertEqual(slots.count, 1 + EmojiCategory.allCases.count, "\(c.name): Frequently used and every category")
            for (a, b) in zip(slots, slots.dropFirst()) {
                XCTAssertEqual(b.minX - a.minX, slots[0].width, accuracy: 1, "\(c.name): category slots are even")
            }
        }
    }

    /// The grid: every column of a section one pitch from the last, rows equal, and each emoji
    /// centred in its cell.
    func testGridColumnsAreEvenAndEmojiCentred() throws {
        for c in cases {
            let (_, panel) = try openPanel(c)
            let grid = try XCTUnwrap(panel.subviews.compactMap { $0 as? UICollectionView }.first, c.name)
            grid.layoutIfNeeded()
            let count = grid.numberOfItems(inSection: 0)
            XCTAssertGreaterThan(count, 8, c.name)
            let frames = (0..<count).compactMap { grid.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame }
            XCTAssertEqual(frames.count, count, c.name)
            let columns = Array(Set(frames.map { ($0.minX * 2).rounded() / 2 })).sorted()
            let rows = Array(Set(frames.map { ($0.minY * 2).rounded() / 2 })).sorted()
            XCTAssertGreaterThan(columns.count, 1, c.name)
            let pitch = columns[1] - columns[0]
            for (a, b) in zip(columns, columns.dropFirst()) {
                XCTAssertEqual(b - a, pitch, accuracy: 1, "\(c.name): grid columns are even")
            }
            for (a, b) in zip(rows, rows.dropFirst()) {
                XCTAssertEqual(b - a, frames[0].height, accuracy: 1, "\(c.name): grid rows are even")
            }

            // The first cell as the grid configures it, at its frame.
            let cell = try XCTUnwrap(panel.collectionView(grid, cellForItemAt: IndexPath(item: 0, section: 0)) as? EmojiCell, c.name)
            cell.frame = frames[0]
            cell.contentView.frame = cell.bounds
            cell.setNeedsLayout()
            cell.layoutIfNeeded()
            let glyph = try XCTUnwrap(cell.contentView.layer.sublayers?.first { $0.contents != nil }, c.name).frame
            XCTAssertEqual(glyph.midX, cell.contentView.bounds.midX, accuracy: 1, "\(c.name): emoji centred across its cell")
            XCTAssertEqual(glyph.midY, cell.contentView.bounds.midY, accuracy: 2, "\(c.name): emoji centred down its cell")
            XCTAssertTrue(cell.contentView.bounds.insetBy(dx: -0.5, dy: -0.5).contains(glyph), "\(c.name): emoji inside its cell")
        }
    }
}
