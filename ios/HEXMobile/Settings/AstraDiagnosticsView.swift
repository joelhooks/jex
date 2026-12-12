import SwiftUI

/// Read the same bounded, content-free reports as the extension, even offline.
/// Checking the relay sends a GET only, with no microphone or inference.
struct AstraDiagnosticsView: View {
    static let disclosure = String(localized: "Jex keeps the last 20 eligible attempts here and sends the build, start method, upload mode, outcome and timings to your relay. Reports contain no audio, text, field IDs or app names. Clearing this list only affects this iPhone.")

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var reports: [AstraDictation.Recent] = []
    @State private var checking = false
    @State private var result: String?
    private let lab = AstraDictation()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        checking = true
                        result = nil
                    } label: {
                        HStack {
                            Label("Check relay", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(checking || !lab.maySend)
                    if let result { Text(result).font(.subheadline) }
                } footer: {
                    Text("Checks the connection and phone access without sending audio.")
                }

                Section {
                    if reports.isEmpty {
                        Text("No recent attempts").foregroundStyle(.secondary)
                    }
                    ForEach(reports) { record in
                        row(record)
                    }
                } header: {
                    Text("Recent attempts")
                } footer: {
                    Text(Self.disclosure)
                }

                if !reports.isEmpty {
                    Button("Clear on this iPhone", role: .destructive) {
                        lab.clearReports()
                        reports = []
                    }
                }
            }
            .navigationTitle("Astra diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { reports = lab.recent }
            .onChange(of: phase) { _, next in
                if next == .active { reports = lab.recent }
            }
            .refreshable { reports = lab.recent }
            .task(id: checking) {
                guard checking else { return }
                let work = lab.usesWorkContext
                let ready = await lab.ready(streaming: lab.streamsAudio, phrases: lab.transcribesPhrases, context: work)
                guard !Task.isCancelled else { return }
                if work {
                    result = ready ? String(localized: "Relay and work profile ready")
                        : String(localized: "Check the relay connection and work profile.")
                } else {
                    result = ready ? String(localized: "Relay ready") : String(localized: "Check Tailscale and the phone allowlist, then try again.")
                }
                checking = false
            }
        }
        .preferredColorScheme(.dark)
    }

    private func row(_ record: AstraDictation.Recent) -> some View {
        let report = record.report
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(report.outcome.label, systemImage: report.outcome.symbol)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(record.at, style: .time).font(.caption)
            }
            if !report.completed { Text("No transcript").font(.subheadline) }
            Text([report.source.title, report.mode.title, report.http == 0 ? nil : "HTTP \(report.http)"]
                .compactMap { $0 }.joined(separator: " · "))
            if report.namedField == false { Text("iOS supplied no field ID at start") }
            if report.wantsStream && report.mode == .clip { Text("Streaming was requested") }
            if let applied = record.contextApplied {
                Label(applied ? String(localized: "Work context used") : String(localized: "Work context unavailable"),
                      systemImage: applied ? "checkmark.circle" : "exclamationmark.circle")
            }
            if let stats = record.phrases {
                Text("Astra calls \(stats.calls) · Started before stop \(stats.early) · Overlap \(stats.overlapMs) ms")
            }
            Text("Audio \(report.audioMs) ms · Decision \(report.decisionMs) ms · Total after stop \(report.resultMs) ms")
            Text(verbatim: "#\(report.reference) · \(report.build)")
                .font(.caption.monospaced())
                .textSelection(.enabled)
        }
        .font(.footnote)
        .monospacedDigit()
        .padding(.vertical, 3)
    }
}

private extension AstraContext.Source {
    var title: String {
        switch self {
        case .app: String(localized: "Jex app")
        case .shortcut: String(localized: "Shortcut")
        case .keyboard: String(localized: "Keyboard")
        case .keyboardAuto: String(localized: "Keyboard auto-start")
        case .warm: String(localized: "Warm mic")
        case .warmAuto: String(localized: "Warm mic auto-start")
        case .handoff: String(localized: "Opened Jex")
        }
    }
}

private extension AstraReport.Mode {
    var title: String {
        switch self {
        case .stream: String(localized: "Streamed")
        case .phrases: String(localized: "Phrase mode")
        case .clip: String(localized: "Sent after stop")
        case .none: String(localized: "No upload")
        }
    }
}
