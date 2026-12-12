import Foundation

/// The app recorder and the keyboard's resampler both write mono PCM16 WAV files.
/// Follow only complete samples. The recorder owns the file, including cleanup.
/// No disk reads or network waits on the audio capture queue.
actor AstraPCMReader {
    private let url: URL
    private var audioOffset: Int?
    private var file: FileHandle?

    init(_ url: URL) { self.url = url }

    /// AVAudioRecorder may add chunks before the audio or leave the size at zero
    /// until stop. Never treat a format, padding, or metadata chunk as samples.
    static func dataOffset(in header: Data) -> Int? {
        func number(_ offset: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | (Int(header[offset + $1]) << (8 * $1)) }
        }
        guard header.count >= 12, header.prefix(4).elementsEqual("RIFF".utf8),
              header[8..<12].elementsEqual("WAVE".utf8) else { return nil }
        var offset = 12
        var validFormat = false
        while offset + 8 <= header.count {
            let tag = header[offset..<(offset + 4)]
            let length = number(offset + 4, 4)
            offset += 8
            if tag.elementsEqual("data".utf8) { return validFormat ? offset : nil }
            guard length <= header.count - offset else { return nil }
            if tag.elementsEqual("fmt ".utf8) {
                guard length >= 16, number(offset, 2) == 1, number(offset + 2, 2) == 1,
                      number(offset + 4, 4) == 16_000, number(offset + 12, 2) == 2,
                      number(offset + 14, 2) == 16 else { return nil }
                validFormat = true
            }
            offset += length + length % 2
        }
        return nil
    }

    func samples(after sent: Int) throws -> Data {
        if file == nil { file = try? FileHandle(forReadingFrom: url) }
        guard let file else { return Data() }
        if audioOffset == nil {
            try file.seek(toOffset: 0)
            if let header = try file.read(upToCount: 4096) {
                audioOffset = Self.dataOffset(in: header)
            }
        }
        guard let audioOffset else { return Data() }
        try file.seek(toOffset: UInt64(audioOffset + sent))
        var result = try file.read(upToCount: 32_768) ?? Data()
        if !result.count.isMultiple(of: 2) { result.removeLast() }
        return result
    }
}

@MainActor
final class AstraStream {
    let mode: AstraUpload.Mode
    let work: AstraWork
    private let reader: AstraPCMReader
    private let url: URL
    private let send: @MainActor (URLRequest) async throws -> Data
    private var polling: Task<Void, Never>?
    private(set) var upload: AstraUpload?
    private(set) var failure: AstraStatus?
    private var stopped = false
    private var isSending = false

    init(file: URL, url: URL, mode: AstraUpload.Mode, work: AstraWork = .off,
         send: @escaping @MainActor (URLRequest) async throws -> Data) {
        reader = AstraPCMReader(file)
        self.url = url
        self.mode = mode
        self.work = work
        self.send = send
    }

    deinit {
        polling?.cancel()
        let pending = upload
        Task { @MainActor in pending?.cancel() }
    }

    /// For warm dictation the extension must have seen the same eligible field
    /// *after* the chunk was captured. Missing permission never advances the stream.
    func start(allowed: @escaping () -> Bool, confirmed: @escaping (TimeInterval) -> Bool,
               status: @escaping (AstraStatus) -> Void) {
        guard polling == nil, !stopped else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(160))
                    guard let self, !self.stopped else { return }
                    guard allowed() else { return self.abort(.onDevice, status) }
                    let sent = self.upload?.written ?? 0
                    let bytes = try await self.reader.samples(after: sent)
                    guard !Task.isCancelled, !self.stopped else { return }
                    guard sent + bytes.count <= self.work.maxBytes else { return self.abort(.tooLong, status) }
                    guard !bytes.isEmpty, sent > 0 || bytes.count >= AstraUpload.minimumBytes else { continue }
                    let readAt = Date().timeIntervalSince1970
                    while !confirmed(readAt) {
                        guard allowed() else { return self.abort(.onDevice, status) }
                        if Date().timeIntervalSince1970 - readAt >= 1.5 {
                            // Before any request, wait for explicit stop permission
                            // and send the whole clip. Never retry a started upload.
                            if self.upload == nil { return }
                            return self.abort(.interrupted, status)
                        }
                        try await Task.sleep(for: .milliseconds(60))
                    }
                    guard !Task.isCancelled, !self.stopped else { return }
                    guard allowed() else { return self.abort(.onDevice, status) }
                    if self.upload == nil {
                        let send = self.send
                        self.upload = AstraUpload(url: self.url, mode: self.mode, work: self.work) { [weak self] request in
                            // A relay can reject a request while we're still recording.
                            // Stop reading the WAV immediately, even if the pipe has room.
                            do {
                                let data = try await send(request)
                                if let self, !self.stopped { self.abort(.unavailable, status) }
                                return data
                            } catch {
                                if let self, !self.stopped { self.abort(.fallback(for: error), status) }
                                throw error
                            }
                        }
                    }
                    guard let upload = self.upload else { return self.abort(.unavailable, status) }
                    try upload.append(bytes)
                    if !self.isSending, upload.written > 0 {
                        self.isSending = true
                        status(self.mode == .onStop ? .streaming : .phrases)
                    }
                } catch {
                    if !Task.isCancelled { self?.abort(.unavailable, status) }
                    return
                }
            }
        }
    }

    /// Freeze the byte offset before closing the WAV. The finalized file fills
    /// the remaining tail, including any resampler and recorder buffers.
    func freeze() {
        stopped = true
        polling?.cancel()
        polling = nil
    }

    // A user can switch styles on the recording panel. Never combine parts
    // that used different upstream prompts or replay them to change the style.
    func styleChanged(verbatim: Bool, status: (AstraStatus) -> Void) {
        guard !stopped, !mode.accepts(verbatim: verbatim) else { return }
        abort(.interrupted, status)
    }

    func cancel() {
        freeze()
        upload?.cancel()
    }

    private func abort(_ cause: AstraStatus, _ status: (AstraStatus) -> Void) {
        failure = cause
        cancel()
        status(cause)
    }
}
