import Foundation
import simd

/// Decides whether a stationary camera has moved, for the two still kinds:
/// a Still Photo restarts its flow when the camera moves between the marker
/// image and the plate, and a Still Camera stops its recording.
///
/// Each frame's ARKit pose is compared with the pose of the marker image. The
/// thresholds start at 1 cm and 0.5 degrees and want tuning on a device
/// against a phone on a tripod, since ARKit's jitter at rest sets the floor.
/// A limited tracking state is unknown, not moved: the pose cannot be trusted
/// either way, and a relocalising camera must not end a take.
///
/// Pure value logic, so it is unit tested against synthetic pose sequences.
struct CameraMotionDetector: Sendable, Equatable {
    static let defaultTranslationThresholdMetres: Float = 0.01
    static let defaultRotationThresholdDegrees: Float = 0.5

    var translationThresholdMetres: Float
    var rotationThresholdDegrees: Float
    private(set) var reference: simd_float4x4?

    init(translationThresholdMetres: Float = CameraMotionDetector.defaultTranslationThresholdMetres,
         rotationThresholdDegrees: Float = CameraMotionDetector.defaultRotationThresholdDegrees) {
        self.translationThresholdMetres = translationThresholdMetres
        self.rotationThresholdDegrees = rotationThresholdDegrees
    }

    var hasReference: Bool { reference != nil }

    /// The pose every later frame is measured against.
    mutating func setReference(_ transform: simd_float4x4) {
        reference = transform
    }

    mutating func clearReference() {
        reference = nil
    }

    /// Whether `transform` sits past either threshold from the reference. False
    /// without a reference, and false while tracking is limited.
    func hasMoved(_ transform: simd_float4x4, trackingLimited: Bool) -> Bool {
        guard let reference, !trackingLimited else { return false }
        return Self.translationDistance(reference, transform) > translationThresholdMetres
            || Self.rotationAngleDegrees(reference, transform) > rotationThresholdDegrees
    }

    /// Distance between the two poses' positions, in metres.
    static func translationDistance(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let pa = SIMD3<Float>(a.columns.3.x, a.columns.3.y, a.columns.3.z)
        let pb = SIMD3<Float>(b.columns.3.x, b.columns.3.y, b.columns.3.z)
        return simd_distance(pa, pb)
    }

    /// The angle of the rotation taking one pose's orientation to the other's,
    /// in degrees.
    static func rotationAngleDegrees(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let qa = simd_quatf(rotationPart(a))
        let qb = simd_quatf(rotationPart(b))
        // The dot of two unit quaternions is cos(half the angle between them);
        // the absolute value folds q and -q, which are one rotation
        let cosHalf = min(1, abs(simd_dot(qa.normalized, qb.normalized)))
        return 2 * acos(cosHalf) * 180 / .pi
    }

    private static func rotationPart(_ m: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(
            SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }
}
