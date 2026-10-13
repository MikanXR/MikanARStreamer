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

    // MARK: - Listing

    func testListPairsSidecarsAndIgnoresStrays() throws {
        let directory = try makeTemporaryDirectory()

        try write("take_a.mp4", in: directory)
        try write("take_a.pose.json", in: directory)
        try write("take_b.jpg", in: directory)
        // A sidecar with no media beside it, and a file that is neither.
        try write("orphan.pose.json", in: directory)
        try write("notes.txt", in: directory)

        let captures = CaptureStore.listCaptures(in: directory)
        XCTAssertEqual(Set(captures.map(\.name)), ["take_a.mp4", "take_b.jpg"])

        let movie = try XCTUnwrap(captures.first { $0.name == "take_a.mp4" })
        XCTAssertEqual(movie.kind, .movie)
        XCTAssertEqual(movie.takeName, "take_a")
        XCTAssertEqual(movie.sidecarURL?.lastPathComponent, "take_a.pose.json")
        XCTAssertGreaterThan(movie.byteCount, 0)

        let photo = try XCTUnwrap(captures.first { $0.name == "take_b.jpg" })
        XCTAssertEqual(photo.kind, .photo)
        XCTAssertNil(photo.sidecarURL)
    }

    func testListPairsDepthSidecars() throws {
        let directory = try makeTemporaryDirectory()
        try write("take_a.mp4", in: directory)
        try write("take_a.pose.json", in: directory)
        try write("take_a.depth.bin", in: directory)
        try write("take_a.conf.bin", in: directory)
        // A movie with only one of the two depth files is not a depth take.
        try write("take_b.mp4", in: directory)
        try write("take_b.depth.bin", in: directory)

        let captures = CaptureStore.listCaptures(in: directory)
        XCTAssertEqual(Set(captures.map(\.name)), ["take_a.mp4", "take_b.mp4"])

        let full = try XCTUnwrap(captures.first { $0.name == "take_a.mp4" })
        XCTAssertTrue(full.hasDepth)
        XCTAssertEqual(full.depthURL?.lastPathComponent, "take_a.depth.bin")
        XCTAssertEqual(full.confidenceURL?.lastPathComponent, "take_a.conf.bin")
        XCTAssertEqual(
            full.sidecarURLs.map(\.lastPathComponent),
            ["take_a.pose.json", "take_a.depth.bin", "take_a.conf.bin"])

        let half = try XCTUnwrap(captures.first { $0.name == "take_b.mp4" })
        XCTAssertFalse(half.hasDepth)
        XCTAssertNil(half.sidecarURL)
        XCTAssertEqual(half.sidecarURLs, [])
    }

    func testMarkerDetection() throws {
        let directory = try makeTemporaryDirectory()
        try write("take_a.mp4", in: directory)
        try write("take_a_marker.jpg", in: directory)

        let captures = CaptureStore.listCaptures(in: directory)
        XCTAssertEqual(captures.first { $0.name == "take_a_marker.jpg" }?.isMarker, true)
        XCTAssertEqual(captures.first { $0.name == "take_a.mp4" }?.isMarker, false)
    }

    func testListIsNewestFirst() throws {
        let directory = try makeTemporaryDirectory()
        try write("oldest.mp4", in: directory, created: Date(timeIntervalSince1970: 1_700_000_000))
        try write("middle.mp4", in: directory, created: Date(timeIntervalSince1970: 1_700_000_100))
        try write("newest.jpg", in: directory, created: Date(timeIntervalSince1970: 1_700_000_200))

        XCTAssertEqual(
            CaptureStore.listCaptures(in: directory).map(\.name),
            ["newest.jpg", "middle.mp4", "oldest.mp4"])
    }

    // MARK: - Deleting

    func testDeleteRemovesMediaAndSidecar() throws {
        let directory = try makeTemporaryDirectory()
        try write("take_a.mp4", in: directory)
        try write("take_a.pose.json", in: directory)

        let capture = try XCTUnwrap(CaptureStore.listCaptures(in: directory).first)
        try CaptureStore.delete(capture)

        XCTAssertTrue(CaptureStore.listCaptures(in: directory).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("take_a.mp4").path))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("take_a.pose.json").path))
    }

    func testDeleteRemovesDepthSidecars() throws {
        let directory = try makeTemporaryDirectory()
        for name in ["take_a.mp4", "take_a.pose.json", "take_a.depth.bin", "take_a.conf.bin"] {
            try write(name, in: directory)
        }

        let capture = try XCTUnwrap(CaptureStore.listCaptures(in: directory).first)
        try CaptureStore.delete(capture)

        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(remaining, [])
    }

    func testDeleteWithoutSidecarSucceeds() throws {
        let directory = try makeTemporaryDirectory()
        try write("take_a.jpg", in: directory)

        let capture = try XCTUnwrap(CaptureStore.listCaptures(in: directory).first)
        XCTAssertNoThrow(try CaptureStore.delete(capture))
        XCTAssertTrue(CaptureStore.listCaptures(in: directory).isEmpty)
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func write(_ name: String, in directory: URL, created: Date? = nil) throws {
        let url = directory.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        if let created {
            try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        }
    }
}
