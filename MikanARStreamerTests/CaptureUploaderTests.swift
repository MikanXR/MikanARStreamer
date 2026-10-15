import XCTest

final class CaptureUploaderTests: XCTestCase {

    func testEveryCaptureLandsInTheCapturesFolder() {
        XCTAssertEqual(CaptureUploader.folderId, "captures")
    }

    func testUploadURLUsesHostPortAndPath() throws {
        let url = try XCTUnwrap(
            CaptureUploader.uploadURL(host: "192.168.1.80", port: 8090, folder: "captures", name: "take.trackcamera"))
        XCTAssertEqual(url.scheme, "http")
        XCTAssertEqual(url.host, "192.168.1.80")
        XCTAssertEqual(url.port, 8090)
        XCTAssertEqual(url.path, "/assets/upload")
        XCTAssertEqual(url.absoluteString,
                       "http://192.168.1.80:8090/assets/upload?folder=captures&name=take.trackcamera")
    }

    /// A space must not break the query and an ampersand must not split it into
    /// an extra parameter, which is what `URLComponents.queryItems` would do.
    func testUploadURLEncodesQueryValues() throws {
        let url = try XCTUnwrap(
            CaptureUploader.uploadURL(host: "mikan.local", port: 8090, folder: "captures", name: "a b & c.stillphoto"))
        XCTAssertEqual(
            url.absoluteString,
            "http://mikan.local:8090/assets/upload?folder=captures&name=a%20b%20%26%20c.stillphoto")
    }

    func testUploadURLRejectsEmptyHost() {
        XCTAssertNil(CaptureUploader.uploadURL(host: "", port: 8090, folder: "captures", name: "take.stillphoto"))
        XCTAssertNil(CaptureUploader.uploadURL(host: "   ", port: 8090, folder: "captures", name: "take.stillphoto"))
    }
}
