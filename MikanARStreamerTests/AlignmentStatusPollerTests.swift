import XCTest

final class AlignmentStatusPollerTests: XCTestCase {

    func testStatusURL() throws {
        let url = try XCTUnwrap(AlignmentStatusPoller.statusURL(host: " 192.168.1.80 ", port: 8090, basePort: 27015))
        XCTAssertEqual(url.absoluteString, "http://192.168.1.80:8090/arkit/alignment?port=27015")
        XCTAssertNil(AlignmentStatusPoller.statusURL(host: "", port: 8090, basePort: 27015))
    }

    func testParseReplies() {
        XCTAssertEqual(
            AlignmentStatusPoller.parse(statusCode: 200, body: Data("{\"marker_visible\": true, \"aligned\": false}".utf8)),
            .unaligned(markerVisible: true))
        XCTAssertEqual(
            AlignmentStatusPoller.parse(statusCode: 200, body: Data("{\"marker_visible\": false, \"aligned\": true}".utf8)),
            .aligned)
        XCTAssertEqual(AlignmentStatusPoller.parse(statusCode: 404, body: Data()), .noSource)
        XCTAssertEqual(AlignmentStatusPoller.parse(statusCode: 504, body: Data()), .unreachable("HTTP 504"))
        XCTAssertEqual(AlignmentStatusPoller.parse(statusCode: 200, body: Data("nope".utf8)), .unreachable("unexpected reply"))
    }
}
