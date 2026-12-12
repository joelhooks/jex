import UIKit
import XCTest
@testable import HEX

@MainActor
final class AstraRoutingTests: XCTestCase {
    private let suite = UUID().uuidString
    private let appearance = UUID()
    private let document = UUID()
    private let relay = URL(string: "https://relay.example.ts.net/v1/dictate")!
    private var lab: AstraDictation!
    private var defaults: UserDefaults!
    private var file: URL!
    private let audio = Data(repeating: 42, count: 16_000)

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        lab = AstraDictation(defaults: defaults, relay: relay)
        lab.isEnabled = true
        lab.transport = { _ in XCTFail("Unexpected upload"); throw URLError(.badURL) }
        file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".wav")
        let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
        writer.append(audio)
        try writer.finish()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file)
        lab = nil
    }

    private func field(_ id: UUID? = nil, appearance: UUID? = nil, visible: Bool = true, access: Bool = true,
                       secure: Bool? = false, keyboard: UIKeyboardType? = .default,
                       content: UITextContentType? = nil, returnKey: UIReturnKeyType? = nil) -> AstraField {
        AstraField(appearance: appearance ?? self.appearance, document: id, visible: visible,
                   fullAccess: access, secure: secure, content: content, keyboard: keyboard,
                   returnKey: returnKey, lab: lab)
    }

    func testWorkContextNeedsExplicitConsentAndAnAuthorizedProfile() async throws {
        XCTAssertFalse(lab.usesWorkContext)
        XCTAssertEqual(field(returnKey: .send).work, .off)
        lab.transport = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.httpBodyStream)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Context"), "work-v1")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Jex-Destination"))
            return Data(#"{"ready":true}"#.utf8)
        }
        let legacy = await lab.ready(context: true)
        XCTAssertFalse(legacy)
        lab.transport = { _ in Data(#"{"ready":true,"context":false}"#.utf8) }
        let unavailable = await lab.ready(context: true)
        XCTAssertFalse(unavailable)
        lab.transport = { _ in Data(#"{"ready":true,"context":true}"#.utf8) }
        let available = await lab.ready(context: true)
        XCTAssertTrue(available)
        XCTAssertFalse(lab.usesWorkContext)
        lab.usesWorkContext = true
        XCTAssertEqual(lab.work, .general)
        XCTAssertFalse(lab.streamsAudio)
        XCTAssertFalse(lab.transcribesPhrases)
        lab.isEnabled = false
        lab.isEnabled = true
        XCTAssertFalse(lab.usesWorkContext)
    }

    func testOnlyCoarseEligibleEditorHintsCrossTheWarmBridgeAndNeverReachReports() async throws {
        lab.usesWorkContext = true
        XCTAssertEqual(field(keyboard: .webSearch).work, .search)
        XCTAssertEqual(field(returnKey: .search).work, .search)
        XCTAssertEqual(field(keyboard: .twitter).work, .post)
        XCTAssertEqual(field(keyboard: .asciiCapable).work, .general)
        XCTAssertEqual(field(secure: true, returnKey: .send).work, .off)
        XCTAssertEqual(field(content: .oneTimeCode, returnKey: .send).work, .off)
        XCTAssertEqual(field(access: false, returnKey: .send).work, .off)
        defaults.set(true, forKey: KeyboardIncognito.key)
        XCTAssertEqual(field(returnKey: .send).work, .off)
        defaults.set(false, forKey: KeyboardIncognito.key)
        let route = AstraKeyboardRoute(field: field(document, returnKey: .send), warm: true, automatic: true)
        let bridge = KeyboardBridge(defaults: defaults)
        bridge.send(.start, jobID: suite, allowsAstra: route.permitted, astraContext: route.context)
        let context = try XCTUnwrap(bridge.latestCommand()?.astraContext)
        XCTAssertEqual(context.work, .message)
        var metrics: URLRequest?
        lab.reportTransport = { request in metrics = request; return Data() }
        lab.transport = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Context"), "work-v1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Destination"), "message")
            XCTAssertEqual(request.httpBody, self.audio)
            XCTAssertFalse(String(describing: request.allHTTPHeaderFields).contains(self.document.uuidString))
            return Data(#"{"text":"A reply.","context":true}"#.utf8)
        }
        let attempt = try XCTUnwrap(AstraAttempt(lab: lab, context: context))
        let text = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
                                            attempt: attempt, allowed: { route.validate(self.field(self.document)) })
        XCTAssertEqual(text, "A reply.")
        attempt.finish(completed: true)
        for _ in 0..<50 where metrics == nil { await Task.yield() }
        let report = try XCTUnwrap(metrics)
        XCTAssertNil(report.value(forHTTPHeaderField: "X-Jex-Context"))
        XCTAssertNil(report.value(forHTTPHeaderField: "X-Jex-Destination"))
        let json = String(decoding: try XCTUnwrap(report.httpBody), as: UTF8.self)
        for term in ["message", "context", "destination", "A reply.", document.uuidString] {
            XCTAssertFalse(json.contains(term))
        }
        XCTAssertEqual(lab.recent.first?.contextApplied, true)
    }

    func testConsentIsFrozenAtStartAndRevocableEvenWhileWaitingForWords() async throws {
        let original = AstraKeyboardRoute(field: field(document), warm: false, automatic: false)
        lab.transport = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Jex-Context"))
            return Data(#"{"text":"Plain"}"#.utf8)
        }
        let attempt = try XCTUnwrap(AstraAttempt(lab: lab, context: original.context))
        lab.usesWorkContext = true
        let first = try await lab.transcript(file: file, seconds: 0.5, verbatim: false, attempt: attempt, allowed: { true })
        XCTAssertEqual(first, "Plain")
        attempt.finish(completed: true)
        XCTAssertNil(lab.recent.first?.contextApplied)
        let context = AstraKeyboardRoute(field: field(document), warm: false, automatic: true).context
        lab.transport = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Context"), "work-v1")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Jex-Destination"))
            self.lab.usesWorkContext = false
            return Data(#"{"text":"Revoked","context":true}"#.utf8)
        }
        let second = try XCTUnwrap(AstraAttempt(lab: lab, context: context))
        let late = try await lab.transcript(file: file, seconds: 0.5, verbatim: false, attempt: second, allowed: { true })
        XCTAssertNil(late)
        second.finish(completed: true)
        XCTAssertEqual(lab.recent.count, 1)
        lab.transport = { _ in XCTFail("Revoked before stop"); return Data() }
        let third = try XCTUnwrap(AstraAttempt(lab: lab, context: context))
        let revoked = try await lab.transcript(file: file, seconds: 0.5, verbatim: false, attempt: third, allowed: { true })
        XCTAssertNil(revoked)
    }

    func testLongHandoffBindsWorkPermissionAndStillRequiresTheOriginalField() {
        let id = UUID().uuidString
        lab.usesWorkContext = true
        let named = field(document, returnKey: .search)
        for end in [field(document), field(UUID())] {
            lab.prepareHandoff(job: id, field: named, now: 100)
            XCTAssertTrue(lab.startHandoff(job: id, now: 101))
            XCTAssertEqual(lab.handoffWork, .search)
            XCTAssertEqual(lab.stopHandoff(job: id, field: end, now: 161), end.document == document)
        }
        lab.prepareHandoff(job: id, field: named, now: 200)
        XCTAssertTrue(lab.startHandoff(job: id, now: 201))
        lab.usesWorkContext = false
        XCTAssertFalse(lab.stopHandoff(job: id, field: named, now: 210))
        lab.prepareHandoff(job: id, field: field(document), now: 300)
        XCTAssertTrue(lab.startHandoff(job: id, now: 301))
        lab.usesWorkContext = true
        XCTAssertFalse(lab.stopHandoff(job: id, field: named, now: 350))
    }

    func testAutomaticAndManualBothPreferAstraInAnOrdinaryVisibleField() async throws {
        var calls = 0
        lab.transport = { request in
            XCTAssertEqual(request.httpBody, self.audio)
            calls += 1
            return Data(#"{"text":"remote"}"#.utf8)
        }
        for id in [document, nil] {
            for warm in [false, true] {
                for automatic in [false, true] {
                    let route = AstraKeyboardRoute(field: field(id), warm: warm, automatic: automatic)
                    let source: AstraContext.Source = warm ? (automatic ? .warmAuto : .warm)
                        : (automatic ? .keyboardAuto : .keyboard)
                    XCTAssertEqual(route.context.source, source)
                    XCTAssertEqual(route.context.namedField, id != nil)
                    XCTAssertTrue(route.permitted)
                    XCTAssertEqual(lab.recordingStatus(eligible: route.permitted), .afterStop)
                    let refreshed = field(id)
                    let bridge = KeyboardBridge(defaults: defaults)
                    bridge.send(.start, jobID: suite, allowsAstra: route.permitted, astraContext: route.context)
                    let command = try XCTUnwrap(bridge.latestCommand())
                    XCTAssertEqual(command.astraContext, route.context)
                    XCTAssertEqual(command.allowsAstra, true)
                    let result = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
                                                          allowed: { route.validate(refreshed) })
                    XCTAssertEqual(result, "remote")
                }
            }
        }
        XCTAssertEqual(calls, 8)
    }

    func testLateDocumentIDBindsOnceWithoutDroppingTheAutoStart() {
        for warm in [true, false] {
            let route = AstraKeyboardRoute(field: field(), warm: warm, automatic: true)
            XCTAssertTrue(route.validate(field(document)))
            XCTAssertTrue(route.validate(field(document)))
            XCTAssertFalse(route.validate(field(UUID())))
            XCTAssertFalse(route.validate(field(document)))
        }
    }

    func testCannotRegainPermissionAfterAFieldChangeOrLossOfAccess() {
        for warm in [true, false] {
            for id in [document, nil] {
                let original = field(id)
                var changes: [AstraField?] = [nil, field(id, appearance: UUID()),
                    field(id, visible: false), field(id, access: false), field(id, secure: true),
                    field(id, keyboard: .emailAddress), field(id, content: .oneTimeCode)]
                if id == nil { changes.append(field(nil, keyboard: .asciiCapable)) }
                else { changes += [field(nil), field(UUID())] }
                for changed in changes {
                    let route = AstraKeyboardRoute(field: original, warm: warm, automatic: true)
                    XCTAssertFalse(route.validate(changed))
                    XCTAssertFalse(route.validate(original))
                    XCTAssertNotNil(route.context.block)
                    XCTAssertNil(AstraAttempt(lab: lab, context: route.context))
                }
            }
        }
    }

    func testNoAstraOrDiagnosticsFromAPrivateDisconnectedOrDisabledStart() {
        let ordinary = field()
        var blocked = [field(secure: true), field(access: false), field(visible: false),
                       field(secure: nil, keyboard: nil), field(keyboard: .URL)]
        for type: UITextContentType in [.username, .password, .newPassword, .creditCardNumber, .emailAddress, .oneTimeCode] {
            blocked.append(field(content: type))
        }
        defaults.set(true, forKey: KeyboardIncognito.key)
        XCTAssertEqual(field().block, .incognito)
        blocked.append(field())
        defaults.set(false, forKey: KeyboardIncognito.key)
        lab.isEnabled = false
        blocked.append(field())
        lab.isEnabled = true
        for start in blocked {
            let route = AstraKeyboardRoute(field: start, warm: false, automatic: false)
            XCTAssertFalse(route.validate(ordinary))
            XCTAssertNil(AstraAttempt(lab: lab, context: route.context))
        }
        XCTAssertTrue(lab.recent.isEmpty)
    }

    func testHandoffNeedsOneFreshKeyboardTapAndTheSameNamedDocument() {
        let id = UUID().uuidString
        let named = field(document)
        XCTAssertFalse(lab.startHandoff(job: id, now: 100))
        for rejected in [field(), field(document, secure: true), field(document, content: .username)] {
            lab.prepareHandoff(job: id, field: rejected, now: 100)
            XCTAssertFalse(lab.startHandoff(job: id, now: 101))
        }
        lab.prepareHandoff(job: id, field: named, now: 100)
        XCTAssertFalse(lab.startHandoff(job: id, now: 111))
        for end in [field(document, appearance: UUID()), field(UUID()), field(), field(document, secure: true)] {
            lab.prepareHandoff(job: id, field: named, now: 120)
            XCTAssertFalse(lab.startHandoff(job: "unrelated", now: 121))
            XCTAssertTrue(lab.startHandoff(job: id, now: 121))
            XCTAssertFalse(lab.startHandoff(job: id, now: 121))
            XCTAssertEqual(lab.stopHandoff(job: id, field: end, now: 125), end.document == document && end.block == nil)
            XCTAssertFalse(lab.stopHandoff(job: id, field: named, now: 125))
        }
        lab.prepareHandoff(job: id, field: named, now: 130)
        lab.isEnabled = false
        lab.isEnabled = true
        XCTAssertFalse(lab.startHandoff(job: id, now: 131))
    }

    func testOneWholeClipAfterMissingInitialWarmConfirmationOnlyIfStopAllowsIt() async throws {
        lab.streamsAudio = true
        var calls = 0
        var confirming = false
        lab.transport = { request in
            calls += 1
            XCTAssertNil(request.httpBodyStream)
            XCTAssertEqual(request.httpBody, self.audio)
            return Data(#"{"text":"confirmed"}"#.utf8)
        }
        let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { true },
            confirmed: { _ in confirming = true; return false }, status: { _ in }))
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(confirming)
        XCTAssertNil(stream.upload)
        XCTAssertNil(stream.failure)
        XCTAssertEqual(calls, 0)
        let text = try await lab.transcript(file: file, seconds: 0.5, verbatim: false, stream: stream, allowed: { true })
        XCTAssertEqual(text, "confirmed")
        let denied = try await lab.transcript(file: file, seconds: 0.5, verbatim: false, allowed: { false })
        XCTAssertNil(denied)
        XCTAssertEqual(calls, 1)
    }

    func testDiagnosticEventMatchesUploadAndContainsOnlyCountersAndEnums() async throws {
        var metrics: URLRequest?
        var attemptNumber: String?
        lab.transport = { request in
            attemptNumber = request.value(forHTTPHeaderField: "X-Jex-Attempt")
            return Data(#"{"text":"private words"}"#.utf8)
        }
        lab.reportTransport = { request in
            XCTAssertNil(metrics)
            metrics = request
            throw URLError(.networkConnectionLost)
        }
        let context = AstraKeyboardRoute(field: field(document), warm: false, automatic: true).context
        let attempt = try XCTUnwrap(AstraAttempt(lab: lab, context: context))
        let result = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
                                              attempt: attempt, allowed: { true })
        XCTAssertEqual(result, "private words")
        attempt.finish(completed: true)
        attempt.finish(completed: true)
        for _ in 0..<50 where metrics == nil { await Task.yield() }
        let sent = try XCTUnwrap(metrics)
        XCTAssertEqual(sent.url, relay.appendingPathComponent("metrics"))
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
        let data = try XCTUnwrap(sent.httpBody)
        XCTAssertLessThanOrEqual(data.count, 512)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["attempt", "build", "source", "namedField", "wantsStream", "mode",
                                         "http", "outcome", "audioMs", "decisionMs", "resultMs", "completed"])
        XCTAssertEqual(Set(json.values.compactMap { $0 as? String }), ["keyboardAuto", "clip", "astra"])
        let report = try XCTUnwrap(lab.recent.first?.report)
        XCTAssertEqual(report, try JSONDecoder().decode(AstraReport.self, from: data))
        XCTAssertEqual(report.reference, attemptNumber)
        XCTAssertEqual(report.audioMs, 500)
        XCTAssertEqual(report.http, 200)
        XCTAssertTrue(report.completed)
        XCTAssertGreaterThanOrEqual(report.resultMs, report.decisionMs)
        XCTAssertEqual(lab.recent.count, 1)
        lab.clearReports()
        XCTAssertTrue(lab.recent.isEmpty)
    }

    func testNoSuccessBadgeOnErrorAndBoundedOfflineHistory() async throws {
        let errors: [(Error, AstraStatus, Int)] = [
            (URLError(.timedOut), .timedOut, 0), (URLError(.cannotFindHost), .offline, 0),
            (AstraHTTPError(status: 403), .denied, 403), (AstraHTTPError(status: 429), .busy, 429),
            (AstraHTTPError(status: 502), .unavailable, 502)
        ]
        for n in 0..<(AstraDictation.reportLimit + 3) {
            let (error, expected, code) = errors[n % errors.count]
            lab.transport = { _ in throw error }
            let attempt = try XCTUnwrap(AstraAttempt(lab: lab, context: .init(source: .app)))
            var states: [AstraStatus] = []
            let result = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
                attempt: attempt, status: { states.append($0) }, allowed: { true })
            XCTAssertNil(result)
            XCTAssertEqual(states, [.sending, expected])
            attempt.finish(completed: true)
            XCTAssertEqual(lab.recent.first?.report.http, code)
            XCTAssertEqual(lab.recent.first?.report.outcome, expected)
        }
        XCTAssertEqual(lab.recent.count, AstraDictation.reportLimit)
        lab.isEnabled = false
        lab.isEnabled = true
        XCTAssertTrue(lab.recent.isEmpty)
    }

    func testRevokedOrChangedFieldNeitherRecordsNorReports() async throws {
        lab.reportTransport = { _ in XCTFail("Unexpected report"); return Data() }
        for reason in [AstraStatus.incognito, .fieldChanged, .protectedField, .onDevice] {
            let attempt = try XCTUnwrap(AstraAttempt(lab: lab, context: .init(source: .keyboard)))
            var state: AstraStatus?
            _ = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
                attempt: attempt, block: { reason }, status: { state = $0 }, allowed: { false })
            XCTAssertEqual(state, reason)
            attempt.finish(completed: true)
        }
        await Task.yield()
        XCTAssertTrue(lab.recent.isEmpty)
    }
}
