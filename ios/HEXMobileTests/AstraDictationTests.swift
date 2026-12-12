import UIKit
import XCTest
@testable import HEX

@MainActor
final class AstraDictationTests: XCTestCase {
    private let relay = URL(string: "https://relay.example.ts.net:8465/v1/dictate")!
    private let suite = UUID().uuidString
    private var defaults: UserDefaults!
    private var file: URL!
    private let samples = Data(repeating: 17, count: 32_000)

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".wav")
        let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
        writer.append(samples)
        _ = try writer.finish()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file)
    }

    func testOnlyConfiguredHTTPSRelay() {
        XCTAssertEqual(AstraDictation.relayURL(relay.absoluteString), relay)
        for value in ["http://relay.example.ts.net/v1/dictate", "https://example.org/v1/dictate",
                      "https://relay.example.ts.net/v1/responses", "https://key@relay.example.ts.net/v1/dictate",
                      "https://relay.example.ts.net/v1/dictate?body=true"] {
            XCTAssertNil(AstraDictation.relayURL(value))
        }
        let lab = AstraDictation(defaults: defaults, relay: relay)
        XCTAssertFalse(lab.isEnabled)
        lab.isEnabled = true
        XCTAssertTrue(AstraDictation(defaults: defaults, relay: relay).isEnabled)
        XCTAssertFalse(AstraDictation(defaults: nil, relay: relay).maySend)
        XCTAssertFalse(AstraDictation(defaults: defaults, relay: nil).maySend)
    }

    func testReadinessChecksPhoneWithNoAudioOrAutomaticOptIn() async {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        lab.transport = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.url, self.relay)
            return Data(#"{"ready":true}"#.utf8)
        }
        let ready = await lab.ready()
        XCTAssertTrue(ready)
        XCTAssertFalse(lab.isEnabled)
        lab.transport = { _ in throw URLError(.notConnectedToInternet) }
        let failed = await lab.ready()
        XCTAssertFalse(failed)
        lab.transport = { _ in Data("{}".utf8) }
        let wrong = await lab.ready()
        XCTAssertFalse(wrong)
    }

    func testFieldPolicy() {
        func permits(_ content: UITextContentType? = nil, keyboard: UIKeyboardType = .default,
                     secure: Bool = false, access: Bool = true) -> Bool {
            AstraDictation.permitsField(fullAccess: access, secure: secure, content: content, keyboard: keyboard)
        }
        XCTAssertTrue(permits())
        XCTAssertFalse(permits(secure: true))
        XCTAssertFalse(permits(access: false))
        for type: UITextContentType in [.username, .emailAddress, .password, .newPassword, .oneTimeCode, .creditCardNumber, .URL] {
            XCTAssertFalse(permits(type))
        }
        for type: UIKeyboardType in [.emailAddress, .URL, .numberPad, .decimalPad, .phonePad] {
            XCTAssertFalse(permits(keyboard: type))
        }
    }

    func testNoUploadIfDisabledPrivateStaleInterruptedOrTooLong() async throws {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        func check(_ seconds: Double = 1, allowed: () -> Bool = { true }) async throws {
            lab.transport = { _ in
                XCTFail("Unexpected upload")
                return Data()
            }
            let result = try await lab.transcript(file: file, seconds: seconds, verbatim: false, allowed: allowed)
            XCTAssertNil(result)
        }
        try await check()
        lab.isEnabled = true
        defaults.set(true, forKey: KeyboardIncognito.key)
        try await check()
        defaults.set(false, forKey: KeyboardIncognito.key)
        try await check(0.1)
        try await check(30.1)
        try await check(allowed: { false })
        var checks = 0
        try await check(allowed: { checks += 1; return checks == 1 })
        XCTAssertEqual(checks, 2)
        try FileManager.default.removeItem(at: file)
        try await check()
    }

    func testOneUploadOnlySamplesAndStyle() async throws {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        lab.isEnabled = true
        for verbatim in [false, true] {
            var count = 0
            lab.transport = { request in
                count += 1
                XCTAssertEqual(request.url, self.relay)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.httpBody, self.samples)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Style"), verbatim ? "verbatim" : "plain")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return Data(#"{"text":"  [laughs] Hello!  "}"#.utf8)
            }
            let result = try await lab.transcript(file: file, seconds: 1, verbatim: verbatim, allowed: { true })
            XCTAssertEqual(count, 1)
            XCTAssertEqual(result, "[laughs] Hello!")
        }
    }

    func testWholeClipReadsEverySampleEvenWhenCoreAudioReturnsShortBuffers() async throws {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        lab.isEnabled = true
        let streamOfBytes = Data((0..<960_002).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ ($0 >> 9)) })
        for frames in [4_799, 4_800, 16_385, 32_000, 151_680, 479_999, 480_000, 480_001] {
            let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
            let expected = Data(streamOfBytes.prefix(frames * 2))
            writer.append(expected)
            XCTAssertEqual(try writer.finish(), Int64(frames))
            var calls = 0
            lab.transport = { request in
                calls += 1
                XCTAssertEqual(request.httpBody, expected, "\(frames) frames")
                return Data(#"{"text":"complete"}"#.utf8)
            }
            // Elapsed capture time can differ slightly from the actual number
            // of samples. Enforce the size limits on the file independently.
            let seconds = min(30.0, max(0.30, Double(frames) / 16_000))
            let result = try await lab.transcript(file: file, seconds: seconds, verbatim: false, allowed: { true })
            let inBounds = (4_800...480_000).contains(frames)
            XCTAssertEqual(calls, inBounds ? 1 : 0, "\(frames) frames")
            XCTAssertEqual(result, inBounds ? "complete" : nil, "\(frames) frames")
        }
    }

    func testWorkWholeClipBoundsBothElapsedTimeAndFinalSampleCount() async throws {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        lab.isEnabled = true
        lab.usesWorkContext = true
        for (duration, frames, allowed) in [(31.222, 499_552, true), (60.0, 960_000, true),
                                            (60.0, 960_001, false), (60.01, 960_000, false)] {
            let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
            writer.append(Data(repeating: 11, count: frames * 2))
            try writer.finish()
            var calls = 0
            lab.transport = { request in
                calls += 1
                XCTAssertEqual(request.httpBody?.count, frames * 2)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Context"), "work-v1")
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Jex-Destination"))
                return Data(#"{"text":"Ready","context":false}"#.utf8)
            }
            let text = try await lab.transcript(file: file, seconds: duration, verbatim: false, allowed: { true })
            XCTAssertEqual(calls, allowed ? 1 : 0)
            XCTAssertEqual(text, allowed ? "Ready" : nil)
        }
    }

    func testFailureFallsBackOnceAndCancellationPropagates() async throws {
        var lab = AstraDictation(defaults: defaults, relay: relay)
        lab.isEnabled = true
        for payload: String? in [nil, "{}", "not-json", #"{"text":"  "}"#, String(repeating: "x", count: 16_385)] {
            var calls = 0
            lab.transport = { _ in
                calls += 1
                guard let payload else { throw URLError(.timedOut) }
                return Data(payload.utf8)
            }
            let result = try await lab.transcript(file: file, seconds: 1, verbatim: false, allowed: { true })
            XCTAssertNil(result)
            XCTAssertEqual(calls, 1)
        }
        do {
            lab.transport = { _ in
                throw CancellationError()
            }
            _ = try await lab.transcript(file: file, seconds: 1, verbatim: false, allowed: { true })
            XCTFail("A cancelled job must not start the local engine")
        } catch is CancellationError {}
        lab.transport = { _ in
            self.defaults.set(false, forKey: AstraDictation.key)
            return Data(#"{"text":"late"}"#.utf8)
        }
        let revoked = try await lab.transcript(file: file, seconds: 1, verbatim: false, allowed: { true })
        XCTAssertNil(revoked)
    }

    func testWarmCommandsRequireExplicitPermission() throws {
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.send(.start, jobID: "test", allowsAstra: true)
        XCTAssertEqual(bridge.latestCommand()?.allowsAstra, true)
        bridge.send(.stop, jobID: "test")
        XCTAssertNil(bridge.latestCommand()?.allowsAstra)
    }
}
