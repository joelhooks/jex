import AVFAudio
import Foundation
import UIKit

/// Only a private build with a relay configured can offer this Lab. No provider key in the app.
@MainActor
struct AstraDictation {
    static let key = "experiments.astraDictation"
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
        nonmutating set { defaults?.set(newValue && relay != nil, forKey: Self.key) }
    }

    var maySend: Bool { isEnabled && !KeyboardIncognito.isOn(in: defaults) }

    static func permitsField(fullAccess: Bool, secure: Bool?, content: UITextContentType?,
                             keyboard: UIKeyboardType?) -> Bool {
        guard fullAccess, keyboard != .URL, content != .URL,
              KeyboardFieldRouting.route(for: keyboard).field.takesWords else { return false }
        return !ClipboardPrivacy.isSensitiveField(isSecureTextEntry: secure, textContentType: content,
                                                  keyboardType: keyboard)
    }

    /// Verify the TLS route and this phone's identity after confirmation, without audio.
    func ready() async -> Bool {
        guard let relay, defaults != nil, !Task.isCancelled else { return false }
        var request = URLRequest(url: relay)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        guard let data = try? await transport(request), !Task.isCancelled,
              let result = try? JSONDecoder().decode([String: Bool].self, from: data)
        else { return false }
        return result["ready"] == true
    }

    /// A nil result uses the existing on-device path. Cancellation must end the whole job.
    func transcript(file: URL, seconds: Double, verbatim: Bool, allowed: () -> Bool) async throws -> String? {
        try Task.checkCancellation()
        guard let relay, maySend, allowed(), (0.30...30).contains(seconds) else { return nil }
        do {
            guard let pcm = try await Self.samples(file) else { return nil }
            try Task.checkCancellation()
            guard maySend, allowed() else { return nil }
            var request = URLRequest(url: relay)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(verbatim ? "verbatim" : "plain", forHTTPHeaderField: "X-Jex-Style")
            request.httpBody = pcm
            let response = try await transport(request)
            try Task.checkCancellation()
            guard maySend, allowed(), response.count <= 16_384 else { return nil }
            let text = try JSONDecoder().decode(Transcript.self, from: response).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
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
        config.timeoutIntervalForResource = 12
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
