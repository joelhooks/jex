import AVFAudio
import Foundation
import UIKit

/// Only a private build with a relay configured can offer this Lab. No provider key in the app.
@MainActor
struct AstraDictation {
    static let key = "experiments.astraDictation"
    static let streamKey = "experiments.astraStream"
    static let phraseKey = "experiments.astraPhrases"
    static let workKey = "experiments.astraWorkContext"
    static let endpoint: URL? = {
        guard let url = Bundle.main.url(forResource: "JexDictationRelay", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let config = try? PropertyListDecoder().decode([String: String].self, from: data)
        else { return nil }
        return relayURL(config["Endpoint"])
    }()
    let defaults: UserDefaults?
    let relay: URL?
    var transport: @MainActor (URLRequest) async throws -> Data = Self.send

    // A test or custom transport never reports to a live service implicitly.
    var reportTransport: (@MainActor (URLRequest) async throws -> Data)?

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults, relay: URL? = endpoint) {
        self.defaults = defaults
        self.relay = relay
        if relay != nil, relay == Self.endpoint { reportTransport = Self.send }
    }

    static func relayURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), url.scheme == "https",
              url.host?.hasSuffix(".ts.net") == true, url.path == "/v1/dictate",
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return nil }
        return url
    }

    var isEnabled: Bool {
        get { relay != nil && defaults?.bool(forKey: Self.key) == true }
        nonmutating set {
            defaults?.set(newValue && relay != nil, forKey: Self.key)
            if !newValue {
                defaults?.removeObject(forKey: Self.streamKey)
                defaults?.removeObject(forKey: Self.phraseKey)
                defaults?.removeObject(forKey: Self.workKey)
                clearReports()
                clearHandoff()
            }
        }
    }

    var streamsAudio: Bool {
        get { isEnabled && defaults?.bool(forKey: Self.streamKey) == true }
        nonmutating set {
            defaults?.set(newValue && isEnabled, forKey: Self.streamKey)
            if !newValue { defaults?.removeObject(forKey: Self.phraseKey) }
        }
    }

    var transcribesPhrases: Bool {
        get { streamsAudio && defaults?.bool(forKey: Self.phraseKey) == true }
        nonmutating set { defaults?.set(newValue && streamsAudio, forKey: Self.phraseKey) }
    }

    var usesWorkContext: Bool {
        get { isEnabled && defaults?.bool(forKey: Self.workKey) == true }
        nonmutating set { defaults?.set(newValue && isEnabled, forKey: Self.workKey) }
    }

    var work: AstraWork { usesWorkContext && maySend ? .general : .off }

    func permitsWork(_ snapshot: AstraWork) -> Bool {
        snapshot == .off || usesWorkContext
    }

    private func permitsStream(_ mode: AstraUpload.Mode) -> Bool {
        streamsAudio && (mode == .onStop || transcribesPhrases)
    }

    func startStream(file: URL, verbatim: Bool = false, attempt: AstraAttempt? = nil,
                     allowed: @escaping () -> Bool,
                     confirmed: @escaping (TimeInterval) -> Bool = { _ in true },
                     status: @escaping (AstraStatus) -> Void) -> AstraStream? {
        guard let relay, streamsAudio, maySend, allowed() else { return nil }
        // Freeze consent at start. Enabling phrases cannot upgrade a live recording.
        let mode: AstraUpload.Mode = transcribesPhrases ? .phrases(verbatim: verbatim) : .onStop
        let snapshot = attempt?.work ?? work
        guard permitsWork(snapshot) else { return nil }
        let stream = AstraStream(file: file, url: relay, mode: mode, work: snapshot) { request in
            try Task.checkCancellation()
            guard permitsWork(snapshot), maySend, permitsStream(mode), allowed() else { throw URLError(.cancelled) }
            if let attempt { return try await attempt.send(request) }
            return try await transport(request)
        }
        stream.start(allowed: { permitsWork(snapshot) && permitsStream(mode) && maySend && allowed() },
                     confirmed: confirmed, status: status)
        return stream
    }

    var maySend: Bool { isEnabled && !KeyboardIncognito.isOn(in: defaults) }

    func recordingStatus(eligible: Bool, block: AstraStatus? = nil) -> AstraStatus? {
        guard isEnabled else { return nil }
        guard maySend else { return .incognito }
        return eligible ? .afterStop : block ?? .onDevice
    }

    static func permitsField(fullAccess: Bool, secure: Bool?, content: UITextContentType?,
                             keyboard: UIKeyboardType?) -> Bool {
        guard fullAccess, keyboard != .URL, content != .URL,
              KeyboardFieldRouting.route(for: keyboard).field.takesWords else { return false }
        return !ClipboardPrivacy.isSensitiveField(isSecureTextEntry: secure, textContentType: content,
                                                  keyboardType: keyboard)
    }

    /// Verify the TLS route and this phone's identity after confirmation, without audio.
    func ready(streaming: Bool = false, phrases: Bool = false, context: Bool = false) async -> Bool {
        guard let relay, defaults != nil, !Task.isCancelled else { return false }
        var request = URLRequest(url: relay)
        request.httpMethod = "GET"
        if context { AstraWork.general.apply(to: &request) }
        if streaming || phrases {
            request.setValue(phrases ? AstraUpload.phraseVersion : AstraUpload.version, forHTTPHeaderField: "X-Jex-Stream")
        }
        request.timeoutInterval = 5
        guard let data = try? await transport(request), !Task.isCancelled,
              let result = try? JSONDecoder().decode([String: Bool].self, from: data)
        else { return false }
        return result["ready"] == true && (!(streaming || phrases) || result["streaming"] == true)
            && (!phrases || result["phrases"] == true) && (!context || result["context"] == true)
    }

    /// A nil result uses the existing on-device path. Cancellation must end the whole job.
    func transcript(file: URL, seconds: Double, verbatim: Bool, stream: AstraStream? = nil,
                    attempt: AstraAttempt? = nil, block: () -> AstraStatus? = { nil },
                    status update: (AstraStatus) -> Void = { _ in }, allowed: () -> Bool) async throws -> String? {
        func status(_ route: AstraStatus) {
            let actual: AstraStatus
            if route == .onDevice {
                actual = KeyboardIncognito.isOn(in: defaults) ? .incognito : block() ?? .onDevice
            } else {
                actual = route
            }
            attempt?.resolved(actual)
            update(actual)
        }
        attempt?.stop(seconds: seconds)
        stream?.freeze()
        defer { stream?.cancel() }
        try Task.checkCancellation()
        let snapshot = stream?.work ?? attempt?.work ?? work
        func permitted() -> Bool {
            maySend && permitsWork(snapshot) && (stream.map { permitsStream($0.mode) } ?? true) && allowed()
        }
        guard let relay, permitted() else { status(.onDevice); return nil }
        guard seconds >= 0.30 else { status(.tooShort); return nil }
        guard seconds <= snapshot.maxSeconds else { status(.tooLong); return nil }
        if let cause = stream?.failure {
            status(cause)
            return nil
        }
        if let stream, !stream.mode.accepts(verbatim: verbatim) {
            status(.interrupted)
            return nil
        }
        do {
            guard let pcm = try? await Self.samples(file, maxFrames: Int64(snapshot.maxBytes / 2)) else {
                try Task.checkCancellation()
                status(.invalidAudio)
                return nil
            }
            try Task.checkCancellation()
            guard permitted() else { status(.onDevice); return nil }
            status(.sending)
            let response: Data
            if let upload = stream?.upload {
                response = try await upload.finish(pcm: pcm, verbatim: verbatim, allowed: permitted)
            } else {
                // A short capture may finish before any samples were flushed to disk.
                var request = URLRequest(url: relay)
                request.httpMethod = "POST"
                snapshot.apply(to: &request)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(verbatim ? "verbatim" : "plain", forHTTPHeaderField: "X-Jex-Style")
                request.httpBody = pcm
                if let attempt { response = try await attempt.send(request) }
                else { response = try await transport(request) }
            }
            try Task.checkCancellation()
            guard permitted() else { status(.onDevice); return nil }
            guard response.count <= 16_384 else { throw URLError(.dataLengthExceedsMaximum) }
            let result = try JSONDecoder().decode(Transcript.self, from: response)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw URLError(.badServerResponse) }
            if let stats = result.phrases { attempt?.received(stats) }
            if snapshot != .off { attempt?.receivedWorkContext(result.context == true) }
            status(.astra)
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            status(permitted() ? AstraStatus.fallback(for: error) : .onDevice)
            return nil
        }
    }

    private struct Transcript: Decodable {
        let text: String
        let phrases: AstraPhraseStats?
        let context: Bool?
    }

    /// Both recorders produce 16 kHz mono PCM16. Send only the samples, never WAV metadata.
    nonisolated private static func samples(_ url: URL, maxFrames: Int64) async throws -> Data? {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        let frames = file.length
        guard format.sampleRate == 16_000, format.channelCount == 1, (4_800...maxFrames).contains(frames) else {
            return nil
        }
        // Core Audio may return a short read even when there are more samples.
        // Drain the file in bounded chunks. Only the complete PCM can be used
        // for the stream's final digest or a whole-clip upload.
        var remaining = AVAudioFrameCount(frames)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: min(remaining, 16_384)) else {
            return nil
        }
        var pcm = Data(capacity: Int(frames) * MemoryLayout<Int16>.size)
        while remaining > 0 {
            try Task.checkCancellation()
            let requested = min(remaining, buffer.frameCapacity)
            try file.read(into: buffer, frameCount: requested)
            let count = buffer.frameLength
            guard count > 0, count <= requested, let samples = buffer.int16ChannelData else { return nil }
            pcm.append(UnsafeBufferPointer(start: samples[0], count: Int(count)))
            remaining -= count
        }
        return pcm
    }

    nonisolated private static func send(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        let extended = request.value(forHTTPHeaderField: "X-Jex-Context") == AstraWork.version
        config.timeoutIntervalForRequest = extended ? 25 : 10
        config.timeoutIntervalForResource = request.httpBodyStream == nil ? (extended ? 28 : 12) : (extended ? 90 : 47)
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { throw AstraHTTPError(status: http.statusCode) }
        guard response.mimeType == "application/json" else { throw URLError(.badServerResponse) }
        return data
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                    willPerformHTTPRedirection response: HTTPURLResponse,
                                    newRequest request: URLRequest,
                                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
