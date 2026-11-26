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

    /// Encoder target bitrate at 30fps, the anchor every other rate scales from.
    /// Measured against 1920x1440, these land at roughly 0.024, 0.072 and 0.145
    /// bits per pixel per frame.
    var baseBitsPerSecond: Int {
        switch self {
        case .low: return 2_000_000
        case .medium: return 6_000_000
        case .high: return 12_000_000
        }
    }

    /// Encoder target bitrate for a given capture rate.
    ///
    /// A preset should mean the same picture quality whatever the frame rate,
    /// and a single fixed number does not deliver that: holding the bitrate flat
    /// makes bits-per-pixel fall fourfold from 15fps to 60fps. Measured, that put
    /// `medium` at 15fps and `high` at 30fps at an identical 0.145 bpp, while
    /// `low` at 60fps fell to 0.012 bpp, far past usable.
    ///
    /// The scaling is deliberately sublinear. Consecutive frames are highly
    /// redundant, so doubling the rate needs roughly 1.5x the bits rather than
    /// 2x; the 0.75 exponent gives that, anchored so 30fps keeps the values
    /// above unchanged.
    func bitsPerSecond(forFPS fps: Int) -> Int {
        let scale = pow(Double(max(fps, 1)) / 30.0, 0.75)
        return Int((Double(baseBitsPerSecond) * scale).rounded())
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

/// The editor's occlusion mesh presets, which the live fusion runs at.
enum FusionPreset: String, CaseIterable, Identifiable, Sendable {
    case tabletop
    case room

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tabletop: return "Tabletop"
        case .room: return "Room"
        }
    }

    var settings: FusionSettings {
        switch self {
        case .tabletop: return .tabletop
        case .room: return .room
        }
    }
}

// MARK: - @AppStorage keys

/// Central list of `UserDefaults`/`@AppStorage` keys so the view and any future
/// consumers agree on the same persisted keys.
enum SettingsKey {
    static let host = "settings.host"
    static let basePort = "settings.basePort"
    static let bitrate = "settings.bitrate"
    static let fps = "settings.fps"
    /// Set once the user has dismissed the settings sheet, so it is offered on
    /// first run only. Deliberately not inferred from `host` differing from its
    /// default, which would reopen settings for anyone whose Mikan host really
    /// is the default address.
    static let configured = "settings.configured"
    static let showFeaturePoints = "settings.showFeaturePoints"
    static let showStatistics = "settings.showStatistics"
    static let captureMode = "settings.captureMode"
    /// Port of MikanXR's HTTP server, which the captures panel uploads to.
    /// Separate from `basePort`: that one is the UDP video stream, this one
    /// is a TCP service the editor already runs for its own asset endpoint.
    static let uploadPort = "settings.uploadPort"
    /// Whether the app finds MikanXR through Bonjour instead of using the typed address.
    static let autoDiscover = "settings.autoDiscover"
    /// Port of MikanXR's client API websocket, which the app connects to as a client.
    static let websocketPort = "settings.websocketPort"
    /// Whether the editor's composited output is received and shown while streaming.
    static let returnFeed = "settings.returnFeed"
    /// UDP port this device receives the return feed on.
    static let returnFeedPort = "settings.returnFeedPort"
    /// Whether a Track Camera take fuses its depth live into a mesh.
    static let fusion = "settings.fusion"
    /// Whether the live mesh is drawn over the camera.
    static let fusionMesh = "settings.fusionMesh"
    /// The editor preset the live fusion runs at.
    static let fusionPreset = "settings.fusionPreset"
}

// MARK: - Defaults

/// Default values used both as `@AppStorage` initial values and for reset.
enum SettingsDefault {
    static let host = "192.168.1.100"
    static let basePort = 27015
    static let bitrate = BitratePreset.medium
    static let fps = TargetFPS.fps30
    static let configured = false
    /// ARKit's own debug overlays, on by default because the live view exists to
    /// show whether tracking is healthy before anything is streamed.
    static let showFeaturePoints = true
    static let showStatistics = true
    static let captureMode = CaptureMode.stream
    /// Matches MikanXR's HTTP server default port.
    static let uploadPort = 8090
    static let autoDiscover = true
    /// Matches MikanXR's websocket API default port.
    static let websocketPort = 8080
    static let returnFeed = false
    /// The conventional RTP port, and the default port of the editor's RTP output.
    static let returnFeedPort = 5004
    /// On, since the mesh shows what the editor's build will make of the
    /// take. Only a Track Camera take uses it, from the depth it records anyway.
    static let fusion = true
    static let fusionMesh = true
    /// A small subject is where detail is judged
    static let fusionPreset = FusionPreset.tabletop
}

// MARK: - Settings snapshot → StreamingConfig

/// An immutable snapshot of the user's configuration, assembled from the persisted
/// `@AppStorage` values in ``SettingsView`` and handed to the ``StreamingSession``.
struct AppSettings: Sendable {
    var host: String
    var basePort: Int
    var bitrate: BitratePreset
    var fps: TargetFPS

    /// Convert into the network-layer configuration consumed by ``StreamingSession``.
    /// `basePort` is clamped into the valid non-privileged UDP range.
    var streamingConfig: StreamingConfig {
        StreamingConfig(
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            basePort: UInt16(clamping: min(max(basePort, 1024), 65535)),
            bitrate: bitrate.bitsPerSecond(forFPS: fps.rawValue),
            fps: fps.rawValue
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
