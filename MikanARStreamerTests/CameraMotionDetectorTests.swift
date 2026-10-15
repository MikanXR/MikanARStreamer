import simd
import XCTest

final class CameraMotionDetectorTests: XCTestCase {

    private func pose(x: Float = 0, y: Float = 0, z: Float = 0, yawDegrees: Float = 0) -> simd_float4x4 {
        let rotation = simd_quatf(angle: yawDegrees * .pi / 180, axis: SIMD3<Float>(0, 1, 0))
        var m = simd_float4x4(rotation)
        m.columns.3 = SIMD4<Float>(x, y, z, 1)
        return m
    }

    func testNoReferenceMeansNoMotion() {
        let detector = CameraMotionDetector()
        XCTAssertFalse(detector.hasReference)
        XCTAssertFalse(detector.hasMoved(pose(x: 5), trackingLimited: false))
    }

    func testJitterUnderTheThresholdsIsNotMotion() {
        var detector = CameraMotionDetector()
        detector.setReference(pose())
        // A tripod's rest jitter: millimetres and a tenth of a degree
        for step in 0..<20 {
            let wobble = Float(step % 3) * 0.002
            XCTAssertFalse(detector.hasMoved(pose(x: wobble, y: -wobble, yawDegrees: 0.1), trackingLimited: false),
                           "step \(step)")
        }
    }

    func testTranslationPastTheThresholdIsMotion() {
        var detector = CameraMotionDetector()
        detector.setReference(pose(x: 1, y: 2, z: 3))
        XCTAssertFalse(detector.hasMoved(pose(x: 1.009, y: 2, z: 3), trackingLimited: false))
        XCTAssertTrue(detector.hasMoved(pose(x: 1.011, y: 2, z: 3), trackingLimited: false))
        XCTAssertTrue(detector.hasMoved(pose(x: 1, y: 2, z: 3.02), trackingLimited: false))
    }

    func testRotationPastTheThresholdIsMotion() {
        var detector = CameraMotionDetector()
        detector.setReference(pose(yawDegrees: 10))
        XCTAssertFalse(detector.hasMoved(pose(yawDegrees: 10.4), trackingLimited: false))
        XCTAssertTrue(detector.hasMoved(pose(yawDegrees: 10.6), trackingLimited: false))
        XCTAssertEqual(CameraMotionDetector.rotationAngleDegrees(pose(yawDegrees: 10), pose(yawDegrees: 40)), 30, accuracy: 0.01)
    }

    func testLimitedTrackingIsUnknownNotMoved() {
        var detector = CameraMotionDetector()
        detector.setReference(pose())
        XCTAssertFalse(detector.hasMoved(pose(x: 1), trackingLimited: true))
        XCTAssertTrue(detector.hasMoved(pose(x: 1), trackingLimited: false))
    }

    func testThresholdsAreTunable() {
        var detector = CameraMotionDetector(translationThresholdMetres: 0.05, rotationThresholdDegrees: 5)
        detector.setReference(pose())
        XCTAssertFalse(detector.hasMoved(pose(x: 0.04, yawDegrees: 4), trackingLimited: false))
        XCTAssertTrue(detector.hasMoved(pose(x: 0.06), trackingLimited: false))
        detector.clearReference()
        XCTAssertFalse(detector.hasMoved(pose(x: 0.06), trackingLimited: false))
    }
}
