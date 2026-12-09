import UIKit
import XCTest
@testable import HEX

/// Jex's way back to iOS's password AutoFill: which fields count as a login's, the strip's
/// Passwords chip switching to Apple's keyboard, and Settings › Keyboard › Switch for passwords.
@MainActor
final class PasswordsChipTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "hex.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testLoginFieldsByContentTypeOrEmailKeyboard() {
        typealias T = KeyboardClipboardTracker
        for type: UITextContentType in [.username, .password, .newPassword, .emailAddress] {
            XCTAssertTrue(T.expectsLogin(textContentType: type), type.rawValue)
        }
        XCTAssertTrue(T.expectsLogin(textContentType: nil, keyboardType: .emailAddress), "Safari's type=\"email\"")
        for type: UITextContentType in [.oneTimeCode, .URL, .name, .givenName, .telephoneNumber, .creditCardNumber] {
            XCTAssertFalse(T.expectsLogin(textContentType: type, keyboardType: .emailAddress), type.rawValue)
        }
        XCTAssertFalse(T.expectsLogin(textContentType: nil))
        XCTAssertFalse(T.expectsLogin(textContentType: nil, keyboardType: .default))
        XCTAssertFalse(T.expectsLogin(textContentType: nil, keyboardType: .URL))
    }

    /// The chip shows in an email field, empty or not, and a tap switches to the next keyboard
    /// (Apple's, where iOS's AutoFill bar offers the saved logins).
    func testThePasswordsChipShowsInAnEmailFieldAndSwitchesKeyboards() throws {
        let field = FixtureTextTarget()
        field.textContentType = .emailAddress
        field.keyboardType = .emailAddress
        field.documentIdentifier = UUID()
        let (view, controller) = makeView(field)

        view.refreshStrip()
        XCTAssertEqual(view.stripOffer, .passwords(canPaste: false))
        let chip = try XCTUnwrap(passwordsChip(in: view))
        XCTAssertFalse(chip.isHidden)
        chip.sendActions(for: .touchUpInside)
        XCTAssertEqual(controller.advances, 1, "one tap, one switch")

        field.insertText("joel@exam")
        view.refreshStrip()
        XCTAssertEqual(view.stripOffer, .passwords(canPaste: false), "still there with an address typed")
        XCTAssertFalse(try XCTUnwrap(passwordsChip(in: view)).isHidden)

        field.textContentType = nil
        field.keyboardType = .default
        view.refreshStrip()
        XCTAssertNil(view.stripOffer, "an ordinary field")
        XCTAssertEqual(passwordsChip(in: view)?.isHidden ?? true, true)
        XCTAssertEqual(controller.advances, 1, "never switches by itself while the setting is off")
    }

    /// Where the switch could land on Emoji, the chip opens iOS's keyboard list instead and a
    /// tap's lift doesn't switch.
    func testWithEmojiOnTheChipOpensTheListInstead() throws {
        let field = FixtureTextTarget()
        field.textContentType = .username
        let (view, controller) = makeView(field, route: .list)
        view.refreshStrip()
        XCTAssertEqual(view.stripOffer, .passwords(canPaste: false, opensList: true))
        try XCTUnwrap(passwordsChip(in: view)).sendActions(for: .touchUpInside)
        XCTAssertEqual(controller.advances, 0)
    }

    /// Switch for passwords: once per field, only in an empty one, only where the next keyboard
    /// is surely Apple's, and never back again within the cooldown.
    func testSwitchForPasswordsHandsOverOncePerField() async throws {
        let field = FixtureTextTarget()
        field.textContentType = .username
        field.documentIdentifier = UUID()
        let (view, controller) = makeView(field)
        view.switchesForPasswords = true

        view.refreshStrip()
        await Task.yield()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.advances, 1, "switched as the login field showed")

        view.refreshStrip()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.advances, 1, "back in the same field: Jex stays")
    }

    func testHandOverRules() {
        let handOver = PasswordsHandOver(defaults: defaults)
        let a = UUID(), b = UUID(), c = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let login = KeyboardClipboardOffer.passwords(canPaste: false)

        XCTAssertFalse(handOver.claim(offer: login, fieldIsEmpty: true, enabled: false, field: a, now: start), "off")
        XCTAssertFalse(handOver.claim(offer: .passwords(canPaste: false, opensList: true), fieldIsEmpty: true, enabled: true, field: a, now: start), "Emoji on")
        XCTAssertFalse(handOver.claim(offer: .code(canPaste: false), fieldIsEmpty: true, enabled: true, field: a, now: start), "a code field")
        XCTAssertFalse(handOver.claim(offer: login, fieldIsEmpty: false, enabled: true, field: a, now: start), "already typing")
        XCTAssertFalse(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: nil, now: start), "an unnamed field")

        XCTAssertTrue(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: a, now: start))
        XCTAssertFalse(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: b, now: start + 5), "within the cooldown")
        XCTAssertFalse(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: a, now: start + 600), "the same field later")
        XCTAssertTrue(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: b, now: start + 30), "the next login field")
        XCTAssertFalse(PasswordsHandOver(defaults: defaults).claim(offer: login, fieldIsEmpty: true, enabled: true, field: b, now: start + 600),
                       "remembered across a new keyboard process")
        XCTAssertTrue(handOver.claim(offer: login, fieldIsEmpty: true, enabled: true, field: c, now: start + 600))
    }

    func testTheSettingIsOffByDefault() {
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.switchForPasswords)
        settings.switchForPasswords = true
        XCTAssertTrue(FullKeyboardSettings(defaults: defaults).switchForPasswords)
    }

    private func makeView(_ field: FixtureTextTarget, route: KeyboardInputModes.Route? = .next) -> (FullKeyboardView, CountingInputController) {
        let model = KeyboardViewModel()
        // Without Full Access Paste never shows, whatever an earlier test left on the clipboard.
        model.hasFullAccess = false
        let view = FullKeyboardView(model: model, target: field)
        view.frame = CGRect(x: 0, y: 0, width: 393, height: 290)
        view.appleKeyboardRoute = { _ in route }
        view.passwordsHandOver = PasswordsHandOver(defaults: defaults)
        let controller = CountingInputController()
        view.hostController = controller
        view.layoutIfNeeded()
        return (view, controller)
    }

    private func passwordsChip(in view: FullKeyboardView) -> UIButton? {
        view.stripView.subviews.compactMap { $0 as? UIButton }.first { $0.configuration?.title == "Passwords" }
    }
}

@MainActor
private final class CountingInputController: UIInputViewController {
    private(set) var advances = 0
    override func advanceToNextInputMode() { advances += 1 }
}
