import UIKit
import XCTest
@testable import HEX

/// Settings › Keyboard › Incognito: while it's on, the same typing that teaches Hex with it off
/// teaches nothing: no learned words, no journal taps or fixes, no Adaptive touch, no typing
/// log and no emoji history.
@MainActor
final class KeyboardIncognitoTests: XCTestCase {
    private var suites: [String] = []
    private var directories: [URL] = []

    override func tearDown() {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    private struct Run {
        var words: [String]
        var taps: Int
        var corrections: Int
        var adaptiveLearning: Bool
        var emoji: Bool
        var typingLog: Bool
    }

    /// Types a slip and its fix, keeps a word explicitly twice, picks an emoji, and asks for a
    /// typing log, with Incognito `on` or off.
    private func run(incognito on: Bool) throws -> Run {
        let suite = "KeyboardIncognitoTests-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = FullKeyboardSettings(defaults: defaults)
        XCTAssertFalse(settings.incognito, "off by default")
        settings.incognito = on
        XCTAssertEqual(KeyboardIncognito.isOn(in: defaults), on)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hex-incognito-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let journalSettings = TypingJournalSettings(defaults: defaults)
        journalSettings.isEnabled = true
        let journal = TypingJournal(directory: directory, settings: journalSettings)

        let store = LearnedWordsStore(defaults: defaults)
        let target = FixtureTextTarget()
        target.autocapitalizationType = UITextAutocapitalizationType.none
        let engine = FullKeyboardEngine(target: target, autocorrect: AutocorrectEngine(learnedWords: store))
        engine.width = 402
        var now: TimeInterval = 100
        engine.clock = { now }
        engine.configureForField()
        engine.journal = journal
        engine.adaptiveTouch = AdaptiveTouch(storage: .memory, settings: AdaptiveTouchSettings(defaults: defaults))
        engine.incognito = settings.incognito

        func tap(_ kind: KeyKind) {
            let frame = engine.layout.key(kind)!.frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            engine.touchBegan(id: 1, at: point)
            engine.touchEnded(id: 1, at: point)
            now += 0.15
        }
        func type(_ text: String) {
            for ch in text { tap(ch == " " ? .space : .character(String(ch))) }
        }

        // A slip erased and retyped (a journal fix) and plenty of taps.
        type("hello ")
        type("teh")
        for _ in 0..<3 { tap(.delete) }
        type("the cat ")
        // An explicit keep, twice: today's store learns the word.
        engine.autocorrect.suppressAndKeep("zorblax")
        engine.autocorrect.suppressAndKeep("zorblax")
        journal.record(.picked, typed: "teh", final: "the")

        let emoji = EmojiUsageStore(defaults: defaults)
        emoji.record("😀")

        let logSettings = TypingLogSettings(defaults: defaults)
        logSettings.isEnabled = true
        // The logger is one per process and writes to the App Group, so only Incognito's
        // refusal is asked for; with it off the switch alone decides.
        let log = on ? TypingLogger.sharedIfEnabled(settings: logSettings, incognito: true) : nil

        return Run(
            words: store.words,
            taps: journal.currentKeys.values.reduce(0) { $0 + $1.count },
            corrections: journal.current.corrections.count,
            adaptiveLearning: engine.adaptiveLearning != nil,
            emoji: !EmojiUsageStore(defaults: defaults).isEmpty,
            typingLog: on ? log != nil : logSettings.isEnabled
        )
    }

    func testNothingIsLearnedWhileIncognitoIsOn() throws {
        // With it off, the same typing learns: the checks below can see learning.
        let off = try run(incognito: false)
        XCTAssertEqual(off.words, ["zorblax"])
        XCTAssertGreaterThan(off.taps, 0)
        XCTAssertGreaterThan(off.corrections, 0)
        XCTAssertTrue(off.adaptiveLearning)
        XCTAssertTrue(off.emoji)
        XCTAssertTrue(off.typingLog, "the log's switch is on")

        let on = try run(incognito: true)
        XCTAssertEqual(on.words, [], "no learned words")
        XCTAssertEqual(on.taps, 0, "no taps in Learn how I type")
        XCTAssertEqual(on.corrections, 0, "no fixes in Learn how I type")
        XCTAssertFalse(on.adaptiveLearning, "Adaptive touch doesn't learn")
        XCTAssertFalse(on.emoji, "no emoji history")
        XCTAssertFalse(on.typingLog, "no typing log")
    }

    func testIncognitoStillAppliesWhatWasLearnedBefore() throws {
        let suite = "KeyboardIncognitoTests-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = LearnedWordsStore(defaults: defaults)
        store.learn("zorblax")
        FullKeyboardSettings(defaults: defaults).incognito = true
        XCTAssertTrue(store.contains("zorblax"), "a word learned before stays")
        store.learn("quibbit")
        XCTAssertFalse(store.contains("quibbit"))
    }
}
