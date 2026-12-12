import Foundation

/// What actually happened to this capture. Independent of typing logs and
/// optional on the bridge so app and keyboard can update separately.
nonisolated enum AstraStatus: String, Codable, Sendable {
    case afterStop, streaming, astra, onDevice, unavailable, tooLong

    var canUpload: Bool { self == .afterStop || self == .streaming }

    var label: String {
        switch self {
        case .afterStop: String(localized: "Astra on stop")
        case .streaming: String(localized: "Streaming to relay")
        case .astra: String(localized: "Astra")
        case .onDevice: String(localized: "On-device")
        case .unavailable: String(localized: "Astra unavailable · On-device")
        case .tooLong: String(localized: "Over 30s · On-device")
        }
    }

    var shortLabel: String {
        switch self {
        case .streaming: String(localized: "Streaming")
        case .unavailable: String(localized: "Local fallback")
        case .tooLong: String(localized: "Local · over 30s")
        default: label
        }
    }
}
