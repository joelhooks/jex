import AVFAudio
import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import HEX

@MainActor
final class AstraStreamTests: XCTestCase {
    private let url = URL(string: "https://relay.example.ts.net/v1/dictate")!
    private let suite = UUID().uuidString
    private var defaults: UserDefaults!
    private var file: URL!
    private var lab: AstraDictation!
    private let first = Data(repeating: 17, count: 16_000)
    private let second = Data(repeating: 31, count: 8_000)

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        file = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".wav")
        lab = AstraDictation(defaults: defaults, relay: url)
        lab.isEnabled = true
        lab.transport = { _ in XCTFail("Unexpected network request"); throw URLError(.badURL) }
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: file)
    }

    private func write(_ pcm: Data) throws {
        let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
        writer.append(pcm)
        try writer.finish()
    }

    private func eventually(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(predicate())
    }

    func testStreamingNeedsSeparateConsentAndAnUpgradedRelay() async throws {
        XCTAssertFalse(lab.streamsAudio)
        XCTAssertNil(lab.startStream(file: file, allowed: { true }, status: { _ in }))
        lab.transport = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBodyStream)
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Stream"), "pcm16-v1")
            return Data(#"{"ready":true}"#.utf8)
        }
        let unsupported = await lab.ready(streaming: true)
        XCTAssertFalse(unsupported)
        lab.transport = { _ in Data(#"{"ready":true,"streaming":true}"#.utf8) }
        let supported = await lab.ready(streaming: true)
        XCTAssertTrue(supported)
        XCTAssertFalse(lab.streamsAudio)
        lab.streamsAudio = true
        XCTAssertTrue(lab.streamsAudio)
        lab.isEnabled = false
        lab.isEnabled = true
        XCTAssertFalse(lab.streamsAudio)
        lab.streamsAudio = true
        XCTAssertNil(lab.startStream(file: file, allowed: { false }, status: { _ in }))
        defaults.set(true, forKey: KeyboardIncognito.key)
        XCTAssertNil(lab.startStream(file: file, allowed: { true }, status: { _ in }))
    }

    func testPhrasesNeedTheirOwnConsentAndCapabilityAndCannotUpgradeAnActiveUpload() async throws {
        lab.transcribesPhrases = true
        XCTAssertFalse(lab.transcribesPhrases)
        lab.streamsAudio = true
        XCTAssertFalse(lab.transcribesPhrases)
        lab.transport = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.httpBodyStream)
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Jex-Style"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Stream"), "pcm16-phrases-v1")
            return Data(#"{"ready":true,"streaming":true}"#.utf8)
        }
        let oldRelay = await lab.ready(phrases: true)
        XCTAssertFalse(oldRelay)
        lab.transport = { _ in Data(#"{"ready":true,"streaming":true,"phrases":true}"#.utf8) }
        let upgraded = await lab.ready(phrases: true)
        XCTAssertTrue(upgraded)
        XCTAssertFalse(lab.transcribesPhrases)

        let existing = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { _ in }))
        defer { existing.cancel() }
        lab.transcribesPhrases = true
        XCTAssertEqual(existing.mode, .onStop)
        XCTAssertTrue(AstraDictation(defaults: defaults, relay: url).transcribesPhrases)
        XCTAssertNil(lab.startStream(file: file, allowed: { false }, status: { _ in }))
        defaults.set(true, forKey: KeyboardIncognito.key)
        XCTAssertNil(lab.startStream(file: file, allowed: { true }, status: { _ in }))
        defaults.set(false, forKey: KeyboardIncognito.key)
        lab.streamsAudio = false
        lab.streamsAudio = true
        XCTAssertFalse(lab.transcribesPhrases)
        lab.transcribesPhrases = true
        lab.isEnabled = false
        lab.isEnabled = true
        lab.streamsAudio = true
        XCTAssertFalse(lab.transcribesPhrases)
    }

    func testPhraseRevocationOrStyleChangeAbortsWithoutCommittingOrRetrying() async throws {
        try write(first)
        lab.streamsAudio = true
        for reason in 0..<4 {
            lab.transcribesPhrases = true
            var calls = 0
            var cancelled = false
            var status: AstraStatus?
            lab.transport = { request in
                calls += 1
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Style"), "plain")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Stream"), "pcm16-phrases-v1")
                defer { cancelled = Task.isCancelled }
                try await Task.sleep(for: .seconds(8))
                return Data(#"{"text":"late"}"#.utf8)
            }
            let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { status = $0 }))
            try await eventually { calls == 1 }
            XCTAssertEqual(status, .phrases)
            stream.styleChanged(verbatim: false) { _ in XCTFail("Same prompt should keep streaming") }
            switch reason {
            case 0: lab.transcribesPhrases = false
            case 1: stream.styleChanged(verbatim: true) { status = $0 }
            case 2: break // Even an unannounced style change at stop must fail closed.
            default:
                lab.transcribesPhrases = false
                try await eventually { stream.failure == .onDevice }
                lab.transcribesPhrases = true
            }
            let result = try await lab.transcript(file: file, seconds: 0.5, verbatim: reason == 2,
                stream: stream, status: { status = $0 }, allowed: { true })
            XCTAssertNil(result)
            XCTAssertEqual(status, reason == 1 || reason == 2 ? .interrupted : .onDevice)
            try await eventually { cancelled }
            XCTAssertEqual(calls, 1)
        }
    }

    func testOnlyPCMDataFromGrowingFileAndPaddedHeaders() async throws {
        let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
        writer.append(first)
        let reader = AstraPCMReader(file)
        var initial = Data()
        for _ in 0..<30 {
            initial = try await reader.samples(after: 0)
            if !initial.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(initial.isEmpty)
        XCTAssertEqual(initial, first.prefix(initial.count))
        writer.append(second)
        try writer.finish()
        let tail = try await reader.samples(after: initial.count)
        XCTAssertEqual(initial + tail, first + second)
        let wav = try Data(contentsOf: file)
        XCTAssertEqual(AstraPCMReader.dataOffset(in: wav), 44)
        for length in 0..<44 { XCTAssertNil(AstraPCMReader.dataOffset(in: wav.prefix(length))) }
        var invalid = wav
        invalid[24] = 1
        XCTAssertNil(AstraPCMReader.dataOffset(in: invalid))
        invalid = wav
        invalid[22] = 2
        XCTAssertNil(AstraPCMReader.dataOffset(in: invalid))
        var padded = wav
        padded.insert(contentsOf: Array("JUNK".utf8) + [3, 0, 0, 0, 11, 22, 33, 0], at: 36)
        XCTAssertEqual(AstraPCMReader.dataOffset(in: padded), 56)
        padded[40] = 255
        XCTAssertNil(AstraPCMReader.dataOffset(in: padded.prefix(56)))
    }

    func testAppleWriterExposesOnlySamplesBeforeTheFileCloses() async throws {
        // The app uses Apple's WAV writer, whose padded header is much larger
        // than the keyboard's 44 bytes. Exercise the live reader on both.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false
        ]
        let writer = try AVAudioFile(forWriting: file, settings: settings, commonFormat: .pcmFormatInt16,
                                     interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 3200))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        let reader = AstraPCMReader(file)
        var expected = Data()
        var uploaded = Data()
        for block in 1...12 {
            for index in 0..<Int(buffer.frameLength) { samples[index] = Int16(block * 257) }
            expected.append(Data(repeating: UInt8(block), count: Int(buffer.frameLength) * 2))
            try writer.write(from: buffer)
            uploaded.append(try await reader.samples(after: uploaded.count))
            XCTAssertTrue(expected.starts(with: uploaded))
        }
        XCTAssertGreaterThanOrEqual(uploaded.count, AstraUpload.minimumBytes)
        writer.close()
        let tail = try await reader.samples(after: uploaded.count)
        XCTAssertEqual(uploaded + tail, expected)
        var calls = 0
        lab.transport = { request in
            calls += 1
            XCTAssertEqual(request.httpBody, expected)
            return Data(#"{"text":"app"}"#.utf8)
        }
        let text = try await lab.transcript(file: file, seconds: 2.4, verbatim: false, allowed: { true })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(text, "app")
    }

    func testWarmPermissionIsBoundToTheJobAndTheCapturedBytes() async throws {
        let bridge = KeyboardBridge(defaults: defaults)
        XCTAssertFalse(bridge.confirmedStream(jobID: "a", after: 5))
        bridge.confirmStream(jobID: "a", at: 5)
        XCTAssertFalse(bridge.confirmedStream(jobID: "b", after: 4.9))
        XCTAssertFalse(bridge.confirmedStream(jobID: "a", after: 5.01))
        XCTAssertFalse(bridge.confirmedStream(jobID: "a", after: 2))
        XCTAssertTrue(bridge.confirmedStream(jobID: "a", after: 4.9))
        try write(first)
        lab.streamsAudio = true
        var allowed = true
        var checked = false
        let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { allowed },
            confirmed: { _ in checked = true; return false }, status: { _ in }))
        try await eventually { checked }
        allowed = false
        try await eventually { stream.failure == .onDevice }
        XCTAssertNil(stream.upload)
    }

    func testUploadStartsBeforeStopAndCommitsFinalSamplesAndStyleOnce() async throws {
        try await checkUpload(finalBlock: Data())
    }

    func testLongStreamCommitsTheCompleteRecordingAfterShortFileReads() async throws {
        // A 9.48 s clip exercises short reads of the finalized file and
        // a pending upload larger than the in-memory pipe.
        try await checkUpload(finalBlock: Data(repeating: 42, count: 279_360))
    }

    func testPhrasesCommitOneRequestAndReportTheActualWorkBeforeStop() async throws {
        try await checkUpload(finalBlock: Data(repeating: 9, count: 144_000), phrases: true)
        let record = try XCTUnwrap(lab.recent.first)
        XCTAssertEqual(record.report.mode, .phrases)
        XCTAssertEqual(record.report.outcome, .astra)
        XCTAssertEqual(record.phrases, AstraPhraseStats(early: 1, calls: 2, overlapMs: 2450))
        XCTAssertFalse(AstraPhraseStats(early: 2, calls: 1, overlapMs: 1).isValid)
        XCTAssertFalse(AstraPhraseStats(early: 3, calls: 4, overlapMs: 1).isValid)
        XCTAssertFalse(AstraPhraseStats(early: 0, calls: 1, overlapMs: 36_000).isValid)
    }

    func testWorkStreamAndPhrasesAcceptLongRecordingsWithoutGrantingOtherModes() async throws {
        lab.usesWorkContext = true
        try await checkUpload(finalBlock: Data(repeating: 8, count: 999_104 - first.count - second.count), work: .search)
        XCTAssertEqual(lab.recent.first?.contextApplied, false) // legacy reply
        XCTAssertFalse(lab.transcribesPhrases)
        try await checkUpload(finalBlock: Data(repeating: 8, count: 1_920_000 - first.count - second.count),
                              phrases: true, work: .search)
        XCTAssertEqual(lab.recent.first?.contextApplied, true)
        XCTAssertEqual(lab.recent.first?.report.audioMs, 60_000)
        XCTAssertEqual(lab.recent.first?.report.mode, .phrases)
    }

    private func checkUpload(finalBlock: Data, phrases: Bool = false, work: AstraWork = .off) async throws {
        lab.streamsAudio = true
        lab.transcribesPhrases = phrases
        var routes = [AstraStatus]()
        var calls = 0
        var received = Data()
        lab.transport = { request in
            calls += 1
            XCTAssertEqual(request.url, self.url)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Style"), phrases ? "verbatim" : nil)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Stream"), phrases ? "pcm16-phrases-v1" : "pcm16-v1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Context"), work == .off ? nil : "work-v1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Jex-Destination"), work == .search ? "search" : nil)
            let input = try XCTUnwrap(request.httpBodyStream)
            input.open()
            defer { input.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while input.streamStatus != .atEnd {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                if input.hasBytesAvailable {
                    let read = input.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    received.append(contentsOf: buffer.prefix(read))
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            if phrases {
                return Data(#"{"text":"A lighthouse.","context":true,"phrases":{"early":1,"calls":2,"overlapMs":2450}}"#.utf8)
            }
            return Data(#"{"text":"A lighthouse."}"#.utf8)
        }
        let writer = try KeyboardPCMFile(url: file, inputSampleRate: 16_000)
        writer.append(first)
        let attempt = AstraAttempt(lab: lab, context: .init(source: .keyboard, work: work))
        let stream = try XCTUnwrap(lab.startStream(file: file, verbatim: phrases, attempt: attempt,
                                                   allowed: { true }, status: { routes.append($0) }))
        try await eventually { received.count >= 9_600 }
        XCTAssertEqual(received, first.prefix(received.count))
        XCTAssertEqual(routes, [phrases ? .phrases : .streaming])
        stream.freeze()
        writer.append(second)
        writer.append(finalBlock)
        try writer.finish()
        let duration = Double(first.count + second.count + finalBlock.count) / 32_000
        let result = try await lab.transcript(file: file, seconds: duration, verbatim: true,
                                               stream: stream, attempt: attempt, status: { routes.append($0) }, allowed: { true })
        attempt?.finish(completed: result != nil)
        let committed = first + second + finalBlock + Data([1])
        XCTAssertEqual(received, committed + Data(SHA256.hash(data: committed)))
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(routes, [phrases ? .phrases : .streaming, .sending, .astra])
        XCTAssertEqual(result, "A lighthouse.")
    }

    func testRevocationDurationAndIncognitoCancelAnUploadWithoutRetry() async throws {
        try write(first)
        for reason in 0..<7 {
            defaults.set(false, forKey: KeyboardIncognito.key)
            lab.isEnabled = true
            lab.streamsAudio = true
            lab.usesWorkContext = reason >= 5
            var calls = 0
            var cancelled = false
            var status: AstraStatus?
            lab.transport = { _ in
                calls += 1
                defer { cancelled = true }
                try await Task.sleep(for: .seconds(8))
                throw URLError(.timedOut)
            }
            let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { status = $0 }))
            try await eventually { calls == 1 }
            if reason == 0 { lab.streamsAudio = false }
            if reason == 1 { defaults.set(true, forKey: KeyboardIncognito.key) }
            if reason == 4 { lab.isEnabled = false }
            if reason == 5 { lab.usesWorkContext = false }
            let seconds = reason == 6 ? 60.1 : (reason == 2 ? 30.1 : 0.5)
            let result = try await lab.transcript(file: file, seconds: seconds,
                verbatim: false, stream: stream, status: { status = $0 }, allowed: { reason != 3 })
            XCTAssertNil(result)
            XCTAssertEqual(status, reason == 2 || reason == 6 ? .tooLong : (reason == 1 ? .incognito : .onDevice))
            try await eventually { cancelled }
            XCTAssertEqual(calls, 1)
        }
    }

    func testStreamFailureFallsBackOnceAndNoStreamUsesTheWholeClip() async throws {
        lab.streamsAudio = true
        try write(first)
        var calls = 0
        var status: AstraStatus?
        lab.transport = { request in
            calls += 1
            XCTAssertNotNil(request.httpBodyStream)
            throw URLError(.timedOut)
        }
        let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { status = $0 }))
        try await eventually { status == .timedOut }
        XCTAssertEqual(stream.failure, .timedOut)
        let failure = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
            stream: stream, status: { status = $0 }, allowed: { true })
        XCTAssertNil(failure)
        XCTAssertEqual(status, .timedOut)
        XCTAssertEqual(calls, 1)
        lab.transport = { request in
            calls += 1
            XCTAssertEqual(request.httpBody, self.first)
            return Data(#"{"text":"done"}"#.utf8)
        }
        let short = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { status = $0 }))
        let result = try await lab.transcript(file: file, seconds: 0.5, verbatim: false,
            stream: short, status: { status = $0 }, allowed: { true })
        XCTAssertEqual(result, "done")
        XCTAssertEqual(status, .astra)
        XCTAssertEqual(calls, 2)
    }

    func testParentCancellationEndsThePendingResponse() async throws {
        lab.streamsAudio = true
        try write(first)
        var started = false
        var cancelled = false
        lab.transport = { _ in
            started = true
            defer { cancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(5))
            return Data(#"{"text":"late"}"#.utf8)
        }
        let stream = try XCTUnwrap(lab.startStream(file: file, allowed: { true }, status: { _ in }))
        try await eventually { started }
        var finishing = false
        let parent = Task {
            try await lab.transcript(file: file, seconds: 0.5, verbatim: false, stream: stream,
                                     status: { finishing = $0 == .sending }, allowed: { true })
        }
        try await eventually { finishing }
        parent.cancel()
        do {
            _ = try await parent.value
            XCTFail("The cancelled job should stop without starting local recognition")
        } catch is CancellationError {}
        try await eventually { cancelled }
    }

    func testRouteBadgeSurvivesTheBridgeWithoutTypingLogs() throws {
        let bridge = KeyboardBridge(defaults: defaults)
        let model = KeyboardViewModel()
        let snap = KeyboardSnapshot(state: .transcribing, heartbeat: 100, expiresAt: 110, jobID: "new",
            activeAstraStatus: .astra, resultAstraStatus: .unavailable)
        bridge.publish(snap)
        let wire = bridge.snapshot()
        XCTAssertNil(wire.stages)
        XCTAssertEqual(wire, snap)
        model.applyBridgeState(hasFullAccess: true, snapshot: wire, isModelInstalled: true, style: .polished,
                               now: 101, animated: false)
        XCTAssertEqual(model.activeAstraStatus, .astra)
        XCTAssertEqual(model.statusSlot, .route(.astra))
        let payload = KeyboardResult(id: "test", transcript: "done", astraStatus: .onDevice)
        let result = try XCTUnwrap(KeyboardLocalCapturePhase.finished(jobID: "1", result: payload)
            .snapshot(now: 101, loudnessDB: -62))
        XCTAssertEqual(result.resultAstraStatus, .onDevice)
        model.showAstraResult(result.resultAstraStatus)
        model.applyBridgeState(hasFullAccess: true, snapshot: result, isModelInstalled: true, style: .polished,
                               now: 101, animated: false)
        XCTAssertEqual(model.statusSlot, .route(.onDevice))
        model.applyBridgeState(hasFullAccess: true, snapshot: KeyboardSnapshot(state: .recording, heartbeat: 101,
            expiresAt: 111, activeAstraStatus: .streaming), isModelInstalled: true, style: .polished, now: 101, animated: false)
        XCTAssertNil(model.astraResult)
        XCTAssertEqual(model.activeAstraStatus, .streaming)
    }

    func testRecordingAndResultIconsAreAccessibleAndSeparateFromUndoOnANarrowKeyboard() throws {
        let panel = HexKeyRecordingPanel(loudness: { -62 })
        defer { panel.tearDown() }
        panel.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        let well = try XCTUnwrap(panel.scope.superview)
        let icon = try XCTUnwrap(well.subviews.compactMap { $0 as? AstraBadgeButton }.first)
        for route in AstraStatus.allCases {
            panel.update(phase: .recording, status: route)
            panel.layoutIfNeeded()
            XCTAssertFalse(icon.isHidden)
            XCTAssertNotNil(icon.image(for: .normal), route.symbol)
            XCTAssertNil(icon.currentTitle)
            XCTAssertEqual(icon.accessibilityLabel, route.label)
            XCTAssertEqual(icon.menu?.title, route.label)
            XCTAssertTrue(icon.showsMenuAsPrimaryAction)
            XCTAssertGreaterThanOrEqual(icon.bounds.width, 38)
            XCTAssertGreaterThan(panel.scope.bounds.width, 100)
            XCTAssertEqual(icon.frame.maxX, panel.scope.frame.minX, accuracy: 0.01)
        }
        panel.update(phase: .recording)
        panel.layoutIfNeeded()
        XCTAssertTrue(icon.isHidden)
        XCTAssertEqual(panel.scope.frame, well.bounds)

        let strip = KeyboardStripView(frame: CGRect(x: 0, y: 0, width: 264, height: 44))
        var undone = false
        strip.onUndoDictation = { undone = true }
        strip.update(suggestions: [], showsUndo: true, statusText: nil, astraResult: .unavailable)
        strip.layoutIfNeeded()
        let chip = try XCTUnwrap(strip.subviews.compactMap { $0 as? UIButton }.first {
            !$0.isHidden && $0.configuration?.title == String(localized: "Undo dictation")
        })
        let badge = try XCTUnwrap(strip.subviews.compactMap { $0 as? AstraBadgeButton }.first)
        XCTAssertEqual(badge.status, .unavailable)
        XCTAssertFalse(badge.isHidden)
        XCTAssertLessThanOrEqual(badge.frame.maxX, chip.frame.minX)
        XCTAssertFalse(undone)
        XCTAssertLessThanOrEqual(chip.frame.maxX, strip.bounds.maxX)
        chip.sendActions(for: .touchUpInside)
        XCTAssertTrue(undone)
        strip.update(suggestions: [], showsUndo: true, statusText: nil)
        XCTAssertEqual(chip.configuration?.title, String(localized: "Undo dictation"))
        XCTAssertTrue(badge.isHidden)
    }
}
