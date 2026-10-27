import XCTest

final class AlignmentMonitorLogicTests: XCTestCase {

    func testStateFollowsTheEditorsFlags() {
        XCTAssertEqual(AlignmentMonitorLogic.state(aligned: true, markerVisible: false, watching: false), .aligned)
        XCTAssertEqual(AlignmentMonitorLogic.state(aligned: true, markerVisible: true, watching: true), .aligned)
        XCTAssertEqual(AlignmentMonitorLogic.state(aligned: false, markerVisible: false, watching: false), .waiting)
        XCTAssertEqual(AlignmentMonitorLogic.state(aligned: false, markerVisible: false, watching: true), .unaligned(markerVisible: false))
        XCTAssertEqual(AlignmentMonitorLogic.state(aligned: false, markerVisible: true, watching: true), .unaligned(markerVisible: true))
    }

    func testSourceLookupByBasePort() {
        let sources = [(id: 3, basePort: 27015), (id: 12, basePort: 27020)]
        XCTAssertEqual(AlignmentMonitorLogic.sourceId(forBasePort: 27020, in: sources), 12)
        XCTAssertEqual(AlignmentMonitorLogic.sourceId(forBasePort: 27015, in: sources), 3)
        XCTAssertNil(AlignmentMonitorLogic.sourceId(forBasePort: 27030, in: sources))
        XCTAssertNil(AlignmentMonitorLogic.sourceId(forBasePort: 27015, in: []))
    }
}
