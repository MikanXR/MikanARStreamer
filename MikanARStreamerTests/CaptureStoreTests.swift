import XCTest

final class CaptureStoreTests: XCTestCase {

    func testTakeNameFormat() throws {
        let name = CaptureStore.makeTakeName()
        let pattern = try NSRegularExpression(pattern: "^take_\\d{8}_\\d{6}$")
        let range = NSRange(name.startIndex..., in: name)
        XCTAssertNotNil(pattern.firstMatch(in: name, range: range), "unexpected take name \(name)")
    }

    /// A fixed instant, checked against the local calendar so the test holds in
    /// any time zone the simulator happens to run in.
    func testTakeNameUsesLocalTime() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let expected = String(
            format: "take_%04d%02d%02d_%02d%02d%02d",
            components.year!, components.month!, components.day!,
            components.hour!, components.minute!, components.second!)
        XCTAssertEqual(CaptureStore.makeTakeName(date: date), expected)
    }

    func testMarkerName() {
        XCTAssertEqual(CaptureStore.markerName(for: "take_20260101_120000"), "take_20260101_120000_marker")
    }

    func testSanitize() {
        XCTAssertEqual(CaptureStore.sanitize("take_1-a"), "take_1-a")
        XCTAssertEqual(CaptureStore.sanitize("../etc/passwd"), "etcpasswd")
        XCTAssertEqual(CaptureStore.sanitize("a b.c"), "abc")
        XCTAssertEqual(CaptureStore.sanitize(""), "take")
        XCTAssertEqual(CaptureStore.sanitize("///"), "take")
        XCTAssertEqual(CaptureStore.sanitize(String(repeating: "x", count: 100)).count, 64)
    }

    func testMediaURLAndRelativePath() {
        let url = CaptureStore.mediaURL(name: "take_20260101_120000", ext: "mp4")
        XCTAssertEqual(url.lastPathComponent, "take_20260101_120000.mp4")
        XCTAssertEqual(url.deletingLastPathComponent().path, CaptureStore.documentsDirectory.path)
        XCTAssertEqual(CaptureStore.relativePath(url), "Documents/take_20260101_120000.mp4")
    }
}
