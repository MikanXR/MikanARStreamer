import Foundation

/// What the capture screen does with each frame.
enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case photo
    case video
    case stream

    var id: String { rawValue }

    /// Human-readable label for the mode picker.
    var label: String {
        switch self {
        case .photo: return "Photo"
        case .video: return "Video"
        case .stream: return "Stream"
        }
    }

    /// SF Symbol name for the mode picker.
    var systemImage: String {
        switch self {
        case .photo: return "camera.fill"
        case .video: return "video.fill"
        case .stream: return "dot.radiowaves.left.and.right"
        }
    }
}
