import Foundation

/// What the capture screen does with each frame: one of the three guided
/// capture kinds, or streaming to the editor.
enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case stillPhoto = "stillphoto"
    case stillCamera = "stillcamera"
    case trackCamera = "trackcamera"
    case stream

    var id: String { rawValue }

    /// Human-readable label for the mode picker.
    var label: String {
        switch self {
        case .stillPhoto: return "Still Photo"
        case .stillCamera: return "Still Camera"
        case .trackCamera: return "Track Camera"
        case .stream: return "Stream"
        }
    }

    /// SF Symbol name for the mode picker.
    var systemImage: String {
        switch self {
        case .stillPhoto: return "camera.fill"
        case .stillCamera: return "video.fill"
        case .trackCamera: return "move.3d"
        case .stream: return "dot.radiowaves.left.and.right"
        }
    }

    /// The archive a capture mode produces, nil for streaming.
    var archiveKind: CaptureArchiveKind? {
        switch self {
        case .stillPhoto: return .stillphoto
        case .stillCamera: return .stillcamera
        case .trackCamera: return .trackcamera
        case .stream: return nil
        }
    }
}
