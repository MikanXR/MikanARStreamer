import Foundation

// MARK: - Persisted-setting option types

/// Video bitrate presets exposed in the settings UI, each mapping to a target Mbps.
enum BitratePreset: String, CaseIterable, Identifiable, Sendable {
    case low
    case medium
    case high

    var id: String { rawValue }

    /// Human-readable label for the segmented picker.
    var label: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    /// Encoder target bitrate in bits-per-second.
    var bitsPerSecond: Int {
        switch self {
        case .low: return 2_000_000
        case .medium: return 6_000_000
        case .high: return 12_000_000
        }
    }
}

/// Target capture frame rate presets.
enum TargetFPS: Int, CaseIterable, Identifiable, Sendable {
    case fps15 = 15
    case fps30 = 30
    case fps60 = 60

    var id: Int { rawValue }

    var label: String { "\(rawValue)" }
}

// MARK: - @AppStorage keys

/// Central list of `UserDefaults`/`@AppStorage` keys so the view and any future
/// consumers agree on the same persisted keys.
enum SettingsKey {
    static let host = "settings.host"
    static let basePort = "settings.basePort"
    static let bitrate = "settings.bitrate"
    static let fps = "settings.fps"
    static let depthEnabled = "settings.depthEnabled"
    static let sendConfidence = "settings.sendConfidence"
    static let matteEnabled = "settings.matteEnabled"
}

// MARK: - Defaults

/// Default values used both as `@AppStorage` initial values and for reset.
enum SettingsDefault {
    static let host = "192.168.1.100"
    static let basePort = 27015
    static let bitrate = BitratePreset.medium
    static let fps = TargetFPS.fps30
    static let depthEnabled = true
    static let sendConfidence = true
    static let matteEnabled = false
}

// MARK: - Settings snapshot → StreamingConfig

/// An immutable snapshot of the user's configuration, assembled from the persisted
/// `@AppStorage` values in ``SettingsView`` and handed to the ``StreamingSession``.
struct AppSettings: Sendable {
    var host: String
    var basePort: Int
    var bitrate: BitratePreset
    var fps: TargetFPS
    var depthEnabled: Bool
    var sendConfidence: Bool
    var matteEnabled: Bool

    /// Convert into the network-layer configuration consumed by ``StreamingSession``.
    /// `basePort` is clamped into the valid UDP range (leaving room for `+1`/`+2`/`+3`).
    var streamingConfig: StreamingConfig {
        StreamingConfig(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            basePort: UInt16(clamping: min(max(basePort, 1024), 65532)),
            bitrate: bitrate.bitsPerSecond,
            fps: fps.rawValue,
            depthEnabled: depthEnabled,
            // Confidence only meaningful when depth is being streamed at all.
            sendConfidence: depthEnabled && sendConfidence,
            // Matte only meaningful when depth is being streamed at all.
            matteEnabled: depthEnabled && matteEnabled
        )
    }

    // MARK: - Host validation

    /// Whether `host` is a syntactically valid IPv4 address or DNS hostname.
    /// Intentionally lenient — a reachability check is out of scope for the UI.
    static func isValidHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253 else { return false }
        return isValidIPv4(trimmed) || isValidHostname(trimmed)
    }

    private static func isValidIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber),
                  let value = Int(part), value >= 0, value <= 255 else {
                return false
            }
        }
        return true
    }

    private static func isValidHostname(_ s: String) -> Bool {
        // Reject anything that looks like a partial/invalid dotted-quad rather than a name.
        let labels = s.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard (1...63).contains(label.count) else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            let ok = label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            guard ok else { return false }
        }
        return true
    }
}
