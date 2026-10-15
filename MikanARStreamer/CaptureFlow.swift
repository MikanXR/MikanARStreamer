import Foundation

/// The steps a guided capture walks. The operator acts on the media steps;
/// packing follows the last of them and leads back to idle.
enum CaptureFlowStep: String, Sendable, Equatable {
    case markerImage = "marker_image"
    case plateImage = "plate_image"
    case readyToRecord = "ready_to_record"
    case recording
    case packing

    /// What the overlay tells the operator to do.
    var prompt: String {
        switch self {
        case .markerImage: return "Place the origin marker in view, then take the marker image."
        case .plateImage: return "Remove the marker, then take the clean plate."
        case .readyToRecord: return "Record when ready."
        case .recording: return "Recording. Stop when the shot is done."
        case .packing: return "Packing the capture…"
        }
    }

    /// The primary button's label, nil while there is nothing to press.
    var actionLabel: String? {
        switch self {
        case .markerImage: return "Take Marker Image"
        case .plateImage: return "Take Plate"
        case .readyToRecord: return "Record"
        case .recording: return "Stop"
        case .packing: return nil
        }
    }
}

/// The step machine behind a guided capture, pure logic with no ARKit or UI
/// dependency so it is unit tested like `CaptureStore`.
///
/// Every kind starts with the marker image, which is what makes a phone
/// capture alignable in the editor. A still photo then takes the clean plate.
/// A still camera takes the plate and records until stopped. A track camera
/// records straight after the marker: the movie itself is the clean footage.
/// Advancing past the last media step enters packing, and completing or
/// cancelling returns to idle.
struct CaptureFlow: Sendable, Equatable {
    private(set) var kind: CaptureArchiveKind?
    private(set) var stepIndex = 0

    static func steps(for kind: CaptureArchiveKind) -> [CaptureFlowStep] {
        switch kind {
        case .stillphoto: return [.markerImage, .plateImage]
        case .stillcamera: return [.markerImage, .plateImage, .readyToRecord, .recording]
        case .trackcamera: return [.markerImage, .readyToRecord, .recording]
        }
    }

    var isActive: Bool { kind != nil }

    /// The current step, nil while idle.
    var step: CaptureFlowStep? {
        guard let kind else { return nil }
        let steps = Self.steps(for: kind)
        return stepIndex < steps.count ? steps[stepIndex] : .packing
    }

    /// From idle only.
    @discardableResult
    mutating func start(_ kind: CaptureArchiveKind) -> Bool {
        guard !isActive else { return false }
        self.kind = kind
        stepIndex = 0
        return true
    }

    /// The next media step, or packing after the last one. False when idle or
    /// already packing.
    @discardableResult
    mutating func advance() -> Bool {
        guard let kind, step != .packing else { return false }
        stepIndex = min(stepIndex + 1, Self.steps(for: kind).count)
        return true
    }

    /// Back to the first step of the same kind, for a still kind whose camera
    /// moved between its photos.
    mutating func restart() {
        stepIndex = 0
    }

    /// Back to idle, from any step.
    mutating func complete() {
        kind = nil
        stepIndex = 0
    }

    mutating func cancel() {
        complete()
    }
}
