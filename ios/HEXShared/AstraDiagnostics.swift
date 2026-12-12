import Foundation

/// Returned by the relay and displayed locally. These counts stay out of
/// the phone report because the relay already measured them.
nonisolated struct AstraPhraseStats: Codable, Equatable, Sendable {
    let early: Int
    let calls: Int
    let overlapMs: Int

    var isValid: Bool {
        (0...2).contains(early) && (1...3).contains(calls)
            && (early...early + 1).contains(calls) && (0...65_000).contains(overlapMs)
            && (early != 0 || overlapMs == 0)
    }
}

/// The complete diagnostics schema. No field ID, input, device identity,
/// error description, headers or URLs. The random number belongs to one clip.
nonisolated struct AstraReport: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable { case none, clip, stream, phrases }
    let attempt: UInt32
    let build: Int
    let source: AstraContext.Source
    let namedField: Bool?
    let wantsStream: Bool
    let mode: Mode
    let outcome: AstraStatus
    let http: Int
    let audioMs: Int
    let decisionMs: Int
    let resultMs: Int
    let completed: Bool

    var reference: String { String(attempt) }
}

/// In-memory until a non-private recording finishes. A stream and its stop
/// share the same trace. The clock starts at stop, before any network wait.
@MainActor
final class AstraAttempt {
    let work: AstraWork
    private let attempt = UInt32.random(in: .min ... .max)
    private let context: AstraContext
    private let lab: AstraDictation
    private let wantsStream: Bool
    private var mode = AstraReport.Mode.none
    private var phraseStats: AstraPhraseStats?
    private var contextApplied: Bool?
    private var http = 0
    private var stoppedAt: TimeInterval?
    private var audioMs = 0
    private var outcome: AstraStatus?
    private var decisionMs = 0
    private var finished = false

    init?(lab: AstraDictation, context: AstraContext) {
        guard lab.maySend, context.block == nil else { return nil }
        self.lab = lab
        self.context = context
        // Older bridge commands lack the new consent snapshot.
        work = context.work ?? .off
        wantsStream = lab.streamsAudio
    }

    func send(_ request: URLRequest) async throws -> Data {
        var request = request
        request.setValue(String(attempt), forHTTPHeaderField: "X-Jex-Attempt")
        if request.value(forHTTPHeaderField: "X-Jex-Stream") == AstraUpload.phraseVersion {
            mode = .phrases
        } else {
            mode = request.httpBodyStream == nil ? .clip : .stream
        }
        do {
            let data = try await lab.transport(request)
            http = 200
            return data
        } catch {
            http = (error as? AstraHTTPError)?.status ?? 0
            throw error
        }
    }

    func received(_ stats: AstraPhraseStats) {
        guard mode == .phrases, stats.isValid, work != .off || stats.overlapMs <= 35_000 else { return }
        phraseStats = stats
    }

    func receivedWorkContext(_ applied: Bool) {
        if work != .off { contextApplied = applied }
    }

    func stop(seconds: Double) {
        stoppedAt = ProcessInfo.processInfo.systemUptime
        audioMs = Self.ms(seconds)
    }

    func resolved(_ status: AstraStatus) {
        outcome = status
        decisionMs = elapsed
    }

    private static func ms(_ seconds: Double) -> Int {
        seconds.isFinite ? Int((min(600, max(0, seconds)) * 1000).rounded()) : 0
    }

    private var elapsed: Int {
        guard let stoppedAt else { return 0 }
        return Self.ms(ProcessInfo.processInfo.systemUptime - stoppedAt)
    }

    /// This runs after local fallback and formatting. Diagnostics never hold
    /// up insertion, consume a dictation slot or retry an audio request.
    func finish(completed: Bool) {
        guard !finished, lab.maySend, !Task.isCancelled, let outcome, stoppedAt != nil else { return }
        finished = true
        switch outcome {
        case .astra, .unavailable, .offline, .timedOut, .denied, .busy, .tooLong, .tooShort,
             .invalidAudio, .interrupted: break
        default: return // no records for privacy, focus changes or revoked permission
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        lab.record(AstraReport(attempt: attempt, build: Int(build ?? "") ?? 0,
                               source: context.source, namedField: context.namedField,
                               wantsStream: wantsStream, mode: mode, outcome: outcome,
                               http: http, audioMs: audioMs, decisionMs: decisionMs,
                               resultMs: elapsed, completed: completed), phrases: phraseStats, contextApplied: contextApplied)
    }
}

extension AstraDictation {
    private static let reportKey = "astra.recentReports.v1"
    static let reportLimit = 20

    struct Recent: Codable, Identifiable {
        let at: Date
        let report: AstraReport
        let phrases: AstraPhraseStats?
        let contextApplied: Bool?
        var id: UInt32 { report.attempt }
    }

    var recent: [Recent] {
        guard maySend, let data = defaults?.data(forKey: Self.reportKey),
              let records = try? JSONDecoder().decode([Recent].self, from: data) else { return [] }
        return records
    }

    func clearReports() {
        defaults?.removeObject(forKey: Self.reportKey)
    }

    func record(_ report: AstraReport, phrases: AstraPhraseStats? = nil, contextApplied: Bool? = nil) {
        guard maySend, let relay, let defaults else { return }
        let records = [Recent(at: Date(), report: report, phrases: phrases, contextApplied: contextApplied)]
            + recent.prefix(Self.reportLimit - 1)
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.reportKey) }
        guard let reportTransport, let body = try? JSONEncoder().encode(report) else { return }
        var request = URLRequest(url: relay.appendingPathComponent("metrics"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 3
        request.httpBody = body
        Task { @MainActor in
            guard maySend else { return }
            _ = try? await reportTransport(request)
        }
    }
}
