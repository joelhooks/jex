import Foundation

/// The checked cloud is reserved for a usable response. A network attempt can
/// still finish locally, even after the relay has received the entire recording.
nonisolated enum AstraStatus: String, Codable, Sendable, CaseIterable {
    case afterStop, streaming, phrases, sending, astra
    case onDevice, incognito, protectedField, fieldChanged, interrupted
    case unavailable, offline, timedOut, denied, busy, tooLong, tooShort, invalidAudio

    var canUpload: Bool { self == .afterStop || self == .streaming || self == .phrases }

    var symbol: String {
        switch self {
        case .afterStop: "icloud"
        case .streaming: "icloud.and.arrow.up"
        case .phrases: "icloud.and.arrow.up.fill"
        case .sending: "icloud.fill"
        case .astra: "checkmark.icloud.fill"
        case .unavailable, .offline, .timedOut, .denied, .busy: "icloud.slash"
        default: "iphone"
        }
    }

    var label: String {
        switch self {
        case .afterStop: String(localized: "Astra on stop")
        case .streaming: String(localized: "Streaming to relay")
        case .phrases: String(localized: "Streaming for phrase transcription")
        case .sending: String(localized: "Waiting for Astra")
        case .astra: String(localized: "Transcribed by Astra")
        case .onDevice: String(localized: "Upload permission unconfirmed · On-device")
        case .incognito: String(localized: "Incognito · On-device")
        case .protectedField: String(localized: "Protected field · On-device")
        case .fieldChanged: String(localized: "Field changed · On-device")
        case .interrupted: String(localized: "Upload interrupted · On-device")
        case .unavailable: String(localized: "Astra unavailable · On-device")
        case .offline: String(localized: "Can’t reach relay · Check Tailscale")
        case .timedOut: String(localized: "Relay timed out · On-device")
        case .denied: String(localized: "Relay denied access · On-device")
        case .busy: String(localized: "Relay busy · On-device")
        case .tooLong: String(localized: "Over the recording limit · On-device")
        case .tooShort: String(localized: "Under 0.3s · On-device")
        case .invalidAudio: String(localized: "Incompatible audio · On-device")
        }
    }

    static func fallback(for error: Error) -> Self {
        if let error = error as? AstraHTTPError {
            switch error.status {
            case 401, 403: return .denied
            case 429: return .busy
            case 408, 504: return .timedOut
            default: return .unavailable
            }
        }
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed,
             .cannotConnectToHost, .networkConnectionLost: return .offline
        case .timedOut: return .timedOut
        default: return .unavailable
        }
    }
}

nonisolated struct AstraHTTPError: Error {
    let status: Int
}
