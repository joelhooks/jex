import CryptoKit
import Foundation

/// Snapshot at capture start. No app identifier, field contents or free-form
/// string can be encoded here. The server owns all actual reference material.
nonisolated enum AstraWork: String, Codable, Sendable {
    case off, general, message, search, post

    static let version = "work-v1"
    var maxSeconds: TimeInterval { self == .off ? 30 : 60 }
    var maxBytes: Int { Int(maxSeconds) * 32_000 }

    func apply(to request: inout URLRequest) {
        guard self != .off else { return }
        request.setValue(Self.version, forHTTPHeaderField: "X-Jex-Context")
        if self != .general {
            request.setValue(rawValue, forHTTPHeaderField: "X-Jex-Destination")
        }
    }
}

/// One HTTP request per recording. The bounded pipe never waits for the network
/// on the capture thread. No end marker is written until the user stops.
@MainActor
final class AstraUpload {
    static let version = "pcm16-v1"
    static let phraseVersion = "pcm16-phrases-v1"

    // The ordinary protocol defers style selection and all inference to
    // stop. Only a separate, explicit mode may send speech to Astra sooner.
    enum Mode: Equatable {
        case onStop
        case phrases(verbatim: Bool)

        func accepts(verbatim: Bool) -> Bool {
            self == .onStop || self == .phrases(verbatim: verbatim)
        }
    }

    private let mode: Mode
    private let maximumBytes: Int
    static let minimumBytes = 9_600
    private let output: OutputStream
    private let response: Task<Data, Error>
    private(set) var written = 0
    private var closed = false

    init?(url: URL, mode: Mode = .onStop, work: AstraWork = .off,
          send: @escaping @MainActor (URLRequest) async throws -> Data) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 65_536, inputStream: &input, outputStream: &output)
        guard let input, let output else { return nil }
        self.mode = mode
        maximumBytes = work.maxBytes
        self.output = output
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        work.apply(to: &request)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        switch mode {
        case .onStop:
            request.setValue(Self.version, forHTTPHeaderField: "X-Jex-Stream")
        case .phrases(let verbatim):
            request.setValue(Self.phraseVersion, forHTTPHeaderField: "X-Jex-Stream")
            request.setValue(verbatim ? "verbatim" : "plain", forHTTPHeaderField: "X-Jex-Style")
        }
        request.httpBodyStream = input
        output.open()
        response = Task { try await send(request) }
    }

    func cancel() {
        response.cancel()
        close()
    }

    private func close() {
        if !closed { output.close() }
        closed = true
    }

    /// Consume only what fits. The caller reads the remainder from the local
    /// recording on the next tick. A stalled connection can't grow a queue.
    func append(_ bytes: Data) throws {
        guard !closed, bytes.count <= maximumBytes - written else { throw URLError(.dataLengthExceedsMaximum) }
        written += try writeAvailable(bytes)
    }

    private func writeAvailable(_ bytes: Data) throws -> Int {
        guard output.streamStatus == .open || output.streamStatus == .writing else {
            throw URLError(.networkConnectionLost)
        }
        return try bytes.withUnsafeBytes { raw in
            guard let start = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            var offset = 0
            while offset < raw.count, output.hasSpaceAvailable {
                let size = output.write(start + offset, maxLength: min(4096, raw.count - offset))
                if size < 0 { throw URLError(.networkConnectionLost) }
                if size == 0 { break }
                offset += size
            }
            return offset
        }
    }

    /// The receiver verifies the entire stream against the authoritative,
    /// finalized samples. A missing, repeated or changed prefix fails closed.
    func finish(pcm: Data, verbatim: Bool, allowed: () -> Bool) async throws -> Data {
        defer { cancel() }
        guard !closed, mode.accepts(verbatim: verbatim), (Self.minimumBytes...maximumBytes).contains(pcm.count),
              pcm.count.isMultiple(of: 2), written <= pcm.count else { throw URLError(.badServerResponse) }
        var digest = SHA256()
        digest.update(data: pcm)
        let style = Data([verbatim ? 1 : 0])
        digest.update(data: style)
        var tail = pcm.dropFirst(written)
        tail.append(style)
        tail.append(contentsOf: digest.finalize())
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !tail.isEmpty {
            try Task.checkCancellation()
            guard allowed(), !closed, ContinuousClock.now < deadline else { throw URLError(.cancelled) }
            let count = try writeAvailable(tail)
            tail = tail.dropFirst(count)
            if !tail.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        close()
        return try await withTaskCancellationHandler {
            try await response.value
        } onCancel: { [response] in
            response.cancel()
        }
    }
}
