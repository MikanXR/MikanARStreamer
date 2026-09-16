import XCTest

final class CaptureUploaderTests: XCTestCase {

    func testFolderIdPerKind() {
        XCTAssertEqual(CaptureUploader.folderId(for: .movie), "movies")
        XCTAssertEqual(CaptureUploader.folderId(for: .photo), "textures")
    }

    func testUploadURLUsesHostPortAndPath() throws {
        let url = try XCTUnwrap(
            CaptureUploader.uploadURL(host: "192.168.1.80", port: 8090, folder: "movies", name: "take.mp4"))
        XCTAssertEqual(url.scheme, "http")
        XCTAssertEqual(url.host, "192.168.1.80")
        XCTAssertEqual(url.port, 8090)
        XCTAssertEqual(url.path, "/assets/upload")
        XCTAssertEqual(url.absoluteString, "http://192.168.1.80:8090/assets/upload?folder=movies&name=take.mp4")
    }

    /// A space must not break the query and an ampersand must not split it into
    /// an extra parameter, which is what `URLComponents.queryItems` would do.
    func testUploadURLEncodesQueryValues() throws {
        let url = try XCTUnwrap(
            CaptureUploader.uploadURL(host: "mikan.local", port: 8090, folder: "movies", name: "a b & c.mp4"))
        XCTAssertEqual(
            url.absoluteString,
            "http://mikan.local:8090/assets/upload?folder=movies&name=a%20b%20%26%20c.mp4")
    }

    func testUploadURLRejectsEmptyHost() {
        XCTAssertNil(CaptureUploader.uploadURL(host: "", port: 8090, folder: "movies", name: "take.mp4"))
        XCTAssertNil(CaptureUploader.uploadURL(host: "   ", port: 8090, folder: "movies", name: "take.mp4"))
    }
}
