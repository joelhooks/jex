import AVFAudio
import Foundation
import UIKit

/// Only a private build with a relay configured can offer this Lab. No provider key in the app.
@MainActor
struct AstraDictation {
    static let key = "experiments.astraDictation"
    static let streamKey = "experiments.astraStream"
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

    init(defaults: UserDefaults? = KeyboardBridge.sharedDefaults, relay: URL? = endpoint) {
        self.defaults = defaults
        self.relay = relay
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
            if !newValue { defaults?.removeObject(forKey: Self.streamKey) }
        }
    }

    var streamsAudio: Bool {
        get { isEnabled && defaults?.bool(forKey: Self.streamKey) == true }
        nonmutating set { defaults?.set(newValue && isEnabled, forKey: Self.streamKey) }
    }

    func startStream(file: URL, allowed: @escaping () -> Bool,
                     confirmed: @escaping (TimeInterval) -> Bool = { _ in true },
                     status: @escaping (AstraStatus) -> Void) -> AstraStream? {
        guard let relay, streamsAudio, maySend, allowed() else { return nil }
        let stream = AstraStream(file: file, url: relay, send: transport)
        stream.start(allowed: { streamsAudio && maySend && allowed() }, confirmed: confirmed, status: status)
        return stream
    }

    var maySend: Bool { isEnabled && !KeyboardIncognito.isOn(in: defaults) }

    func recordingStatus(eligible: Bool) -> AstraStatus? {
        guard isEnabled else { return nil }
        return eligible ? .afterStop : .onDevice
    }

    static func permitsField(fullAccess: Bool, secure: Bool?, content: UITextContentType?,
                             keyboard: UIKeyboardType?) -> Bool {
        guard fullAccess, keyboard != .URL, content != .URL,
              KeyboardFieldRouting.route(for: keyboard).field.takesWords else { return false }
        return !ClipboardPrivacy.isSensitiveField(isSecureTextEntry: secure, textContentType: content,
                                                  keyboardType: keyboard)
    }

    /// Verify the TLS route and this phone's identity after confirmation, without audio.
    func ready(streaming: Bool = false) async -> Bool {
        guard let relay, defaults != nil, !Task.isCancelled else { return false }
        var request = URLRequest(url: relay)
        request.httpMethod = "GET"
        if streaming { request.setValue(AstraUpload.version, forHTTPHeaderField: "X-Jex-Stream") }
        request.timeoutInterval = 5
        guard let data = try? await transport(request), !Task.isCancelled,
              let result = try? JSONDecoder().decode([String: Bool].self, from: data)
        else { return false }
        return result["ready"] == true && (!streaming || result["streaming"] == true)
    }

    /// A nil result uses the existing on-device path. Cancellation must end the whole job.
    func transcript(file: URL, seconds: Double, verbatim: Bool, stream: AstraStream? = nil,
                    status: (AstraStatus) -> Void = { _ in }, allowed: () -> Bool) async throws -> String? {
        stream?.freeze()
        defer { stream?.cancel() }
        try Task.checkCancellation()
        func permitted() -> Bool {
            maySend && (stream == nil || streamsAudio) && allowed()
        }
        guard let relay, permitted(), (0.30...30).contains(seconds) else {
            status(seconds > 30 ? .tooLong : .onDevice)
            return nil
        }
        if let cause = stream?.failure {
            status(cause)
            return nil
        }
        do {
            guard let pcm = try await Self.samples(file) else { status(.onDevice); return nil }
            try Task.checkCancellation()
            guard permitted() else { status(.onDevice); return nil }
            status(.astra)
            let response: Data
            if let upload = stream?.upload {
                response = try await upload.finish(pcm: pcm, verbatim: verbatim, allowed: permitted)
            } else {
                // A short capture may finish before any samples were flushed to disk.
                var request = URLRequest(url: relay)
                request.httpMethod = "POST"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(verbatim ? "verbatim" : "plain", forHTTPHeaderField: "X-Jex-Style")
                request.httpBody = pcm
                response = try await transport(request)
            }
            try Task.checkCancellation()
            guard permitted() else { status(.onDevice); return nil }
            guard response.count <= 16_384 else { throw URLError(.dataLengthExceedsMaximum) }
            let text = try JSONDecoder().decode(Transcript.self, from: response).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw URLError(.badServerResponse) }
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            status(.unavailable)
            return nil
        }
    }

    private struct Transcript: Decodable { let text: String }

    /// Both recorders produce 16 kHz mono PCM16. Send only the samples, never WAV metadata.
    nonisolated private static func samples(_ url: URL) async throws -> Data? {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1, (4800...480_000).contains(file.length),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))
        else { return nil }
        try file.read(into: buffer)
        guard buffer.frameLength == buffer.frameCapacity, let samples = buffer.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(buffer.frameLength) * 2)
    }

    nonisolated private static func send(_ request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = request.httpBodyStream == nil ? 12 : 47
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType == "application/json"
        else { throw URLError(.badServerResponse) }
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
