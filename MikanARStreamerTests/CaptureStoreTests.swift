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
        let url = CaptureStore.mediaURL(name: "take_20260101_120000", ext: "trackcamera")
        XCTAssertEqual(url.lastPathComponent, "take_20260101_120000.trackcamera")
        XCTAssertEqual(url.deletingLastPathComponent().path, CaptureStore.documentsDirectory.path)
        XCTAssertEqual(CaptureStore.relativePath(url), "Documents/take_20260101_120000.trackcamera")
    }

    // MARK: - Listing

    func testListReadsArchivesAndSkipsEverythingElse() throws {
        let directory = try makeTemporaryDirectory()

        try writeArchive("take_a.trackcamera", kind: .trackcamera, in: directory, withDepth: true)
        try writeArchive("take_b.stillphoto", kind: .stillphoto, in: directory, interrupted: false)
        try writeArchive("take_c.stillcamera", kind: .stillcamera, in: directory, interrupted: true)
        // Loose media, a stray file, and an archive that is not one
        try write("loose.mp4", in: directory)
        try write("notes.txt", in: directory)
        try write("broken.trackcamera", in: directory)

        let captures = CaptureStore.listCaptures(in: directory)
        XCTAssertEqual(Set(captures.map(\.name)), ["take_a.trackcamera", "take_b.stillphoto", "take_c.stillcamera"])

        let track = try XCTUnwrap(captures.first { $0.name == "take_a.trackcamera" })
        XCTAssertEqual(track.kind, .trackcamera)
        XCTAssertEqual(track.takeName, "take_a")
        XCTAssertTrue(track.hasDepth)
        XCTAssertFalse(track.isInterrupted)
        XCTAssertGreaterThan(track.byteCount, 0)

        let still = try XCTUnwrap(captures.first { $0.name == "take_c.stillcamera" })
        XCTAssertTrue(still.isInterrupted)
        XCTAssertFalse(still.hasDepth)
    }

    func testListIsNewestFirst() throws {
        let directory = try makeTemporaryDirectory()
        try writeArchive("oldest.stillphoto", kind: .stillphoto, in: directory, created: Date(timeIntervalSince1970: 1_700_000_000))
        try writeArchive("middle.stillphoto", kind: .stillphoto, in: directory, created: Date(timeIntervalSince1970: 1_700_000_100))
        try writeArchive("newest.stillphoto", kind: .stillphoto, in: directory, created: Date(timeIntervalSince1970: 1_700_000_200))

        XCTAssertEqual(
            CaptureStore.listCaptures(in: directory).map(\.name),
            ["newest.stillphoto", "middle.stillphoto", "oldest.stillphoto"])
    }

    // MARK: - Deleting

    func testDeleteRemovesTheOneFile() throws {
        let directory = try makeTemporaryDirectory()
        try writeArchive("take_a.stillphoto", kind: .stillphoto, in: directory)
        try write("other.mp4", in: directory)

        let capture = try XCTUnwrap(CaptureStore.listCaptures(in: directory).first)
        try CaptureStore.delete(capture)

        XCTAssertTrue(CaptureStore.listCaptures(in: directory).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["other.mp4"])
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func write(_ name: String, in directory: URL) throws {
        try Data("x".utf8).write(to: directory.appendingPathComponent(name))
    }

    /// A small archive of the kind, with placeholder members
    private func writeArchive(_ name: String, kind: CaptureArchiveKind, in directory: URL,
                              withDepth: Bool = false, interrupted: Bool = false, created: Date? = nil) throws {
        let scratch = directory.appendingPathComponent(".scratch-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        var members: [CaptureMemberRole: URL] = [:]
        func member(_ role: CaptureMemberRole, _ file: String, _ content: String) throws {
            let url = scratch.appendingPathComponent(file)
            try Data(content.utf8).write(to: url)
            members[role] = url
        }
        let track = "{\"format\": \"mikan-pose-track\", \"version\": 1, \"session_id\": \"s\", \"image_width\": 4, "
            + "\"image_height\": 3, \"first_capture_timestamp_us\": 0, \"frames\": []}"
        switch kind {
        case .stillphoto:
            try member(.plateImage, "plate.jpg", "plate")
        case .stillcamera:
            try member(.movie, "movie.mp4", "movie")
        case .trackcamera:
            try member(.movie, "movie.mp4", "movie")
            try member(.moviePose, "movie.pose.json", track)
            if withDepth {
                try member(.depth, "movie.depth.bin", "dd")
                try member(.confidence, "movie.conf.bin", "c")
            }
        }

        var manifest = CaptureManifest(kind: kind, sessionId: "s", createdUtc: CaptureManifest.makeCreatedUtc())
        manifest.interrupted = interrupted
        let url = directory.appendingPathComponent(name)
        try CaptureArchiveWriter.write(to: url, manifest: manifest, memberFiles: members)
        if let created {
            try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        }
    }
}
