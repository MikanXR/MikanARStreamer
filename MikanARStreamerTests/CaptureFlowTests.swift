import XCTest

final class CaptureFlowTests: XCTestCase {

    func testStepsPerKind() {
        XCTAssertEqual(CaptureFlow.steps(for: .stillphoto), [.markerImage, .plateImage])
        XCTAssertEqual(CaptureFlow.steps(for: .stillcamera), [.markerImage, .plateImage, .readyToRecord, .recording])
        XCTAssertEqual(CaptureFlow.steps(for: .trackcamera), [.markerImage, .readyToRecord, .recording])
    }

    func testEachKindWalksIntoPackingThenIdle() {
        var flow = CaptureFlow()
        XCTAssertFalse(flow.isActive)
        XCTAssertNil(flow.step)
        XCTAssertFalse(flow.advance())

        for kind in CaptureArchiveKind.allCases {
            let steps = CaptureFlow.steps(for: kind)
            XCTAssertTrue(flow.start(kind))
            XCTAssertFalse(flow.start(kind), "a second start is refused while active")
            XCTAssertEqual(flow.kind, kind)
            for (index, step) in steps.enumerated() {
                XCTAssertEqual(flow.step, step, "\(kind) step \(index)")
                XCTAssertTrue(flow.advance())
            }
            XCTAssertEqual(flow.step, .packing)
            XCTAssertFalse(flow.advance(), "packing is the last step")
            flow.complete()
            XCTAssertFalse(flow.isActive)
            XCTAssertNil(flow.kind)
        }
    }

    func testCancelFromEveryStep() {
        var flow = CaptureFlow()
        let steps = CaptureFlow.steps(for: .stillcamera)
        for cancelAt in 0...steps.count {
            flow.start(.stillcamera)
            for _ in 0..<cancelAt { flow.advance() }
            flow.cancel()
            XCTAssertFalse(flow.isActive, "cancel at step \(cancelAt)")
            XCTAssertNil(flow.step)
        }
    }

    func testRestartReturnsToTheMarkerImage() {
        var flow = CaptureFlow()
        flow.start(.stillphoto)
        flow.advance()
        XCTAssertEqual(flow.step, .plateImage)
        flow.restart()
        XCTAssertEqual(flow.step, .markerImage)
        XCTAssertEqual(flow.kind, .stillphoto)
    }

    func testStepTextForTheOverlay() {
        XCTAssertEqual(CaptureFlowStep.readyToRecord.actionLabel, "Record")
        XCTAssertEqual(CaptureFlowStep.recording.actionLabel, "Stop")
        XCTAssertNil(CaptureFlowStep.packing.actionLabel)
        XCTAssertEqual(CaptureFlowStep.markerImage.rawValue, "marker_image")
        XCTAssertEqual(CaptureFlowStep.readyToRecord.rawValue, "ready_to_record")
    }
}
