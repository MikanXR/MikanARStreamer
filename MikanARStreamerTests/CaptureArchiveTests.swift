import XCTest

final class CaptureArchiveTests: XCTestCase {

    func testManifestRoundTripsAndValidates() throws {
        var manifest = CaptureManifest(kind: .trackcamera, sessionId: "7c1d1a2e-1111-4a4a-9b9b-0123456789ab",
                                       createdUtc: CaptureManifest.makeCreatedUtc(Date(timeIntervalSince1970: 0)))
        manifest.interrupted = true
        manifest.members = [.movie: "movie.mp4", .moviePose: "movie.pose.json", .markerImage: "marker.jpg",
                            .markerPose: "marker.pose.json", .depth: "movie.depth.bin", .confidence: "movie.conf.bin"]
        XCTAssertEqual(manifest.createdUtc, "1970-01-01T00:00:00Z")
        XCTAssertNoThrow(try manifest.validate())

        let decoded = try CaptureManifest.decode(try manifest.encoded())
        XCTAssertEqual(decoded, manifest)

        // The JSON carries the editor's keys
        let json = try XCTUnwrap(String(data: try manifest.encoded(), encoding: .utf8))
        XCTAssertTrue(json.contains("\"session_id\""))
        XCTAssertTrue(json.contains("\"pose_space\" : \"arkit_world\""))
        XCTAssertTrue(json.contains("\"movie_pose\" : \"movie.pose.json\""))

        // Each kind's required members, and the depth pairing
        var stillPhoto = CaptureManifest(kind: .stillphoto, sessionId: "s", createdUtc: "")
        XCTAssertThrowsError(try stillPhoto.validate())
        stillPhoto.members[.plateImage] = "plate.jpg"
        XCTAssertNoThrow(try stillPhoto.validate())

        var trackCamera = CaptureManifest(kind: .trackcamera, sessionId: "s", createdUtc: "")
        trackCamera.members[.movie] = "movie.mp4"
        XCTAssertThrowsError(try trackCamera.validate())
        trackCamera.members[.moviePose] = "movie.pose.json"
        XCTAssertNoThrow(try trackCamera.validate())
        trackCamera.members[.depth] = "movie.depth.bin"
        XCTAssertThrowsError(try trackCamera.validate())
        trackCamera.members[.confidence] = "movie.depth.bin"
        XCTAssertThrowsError(try trackCamera.validate(), "two roles on one name")
        trackCamera.members[.confidence] = "movie.conf.bin"
        XCTAssertNoThrow(try trackCamera.validate())
        trackCamera.members[.plateImage] = CaptureManifest.memberName
        XCTAssertThrowsError(try trackCamera.validate())
    }

    func testMemberNameRules() {
        XCTAssertTrue(CaptureArchiveWriter.isValidMemberName("movie.mp4"))
        XCTAssertTrue(CaptureArchiveWriter.isValidMemberName(String(repeating: "a", count: 100)))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName(String(repeating: "a", count: 101)))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName(""))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName("."))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName("a/b"))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName("a\\b"))
        XCTAssertFalse(CaptureArchiveWriter.isValidMemberName("café.jpg"))
    }

    func testUstarHeaderRoundTrips() throws {
        let block = UstarHeader.make(name: "movie.mp4", size: 123_456_789, modificationTime: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(block.count, 512)
        let parsed = try UstarHeader.parse(block)
        XCTAssertEqual(parsed.name, "movie.mp4")
        XCTAssertEqual(parsed.size, 123_456_789)

        // A directory, a GNU header, and a prefix are refused
        var directory = block
        directory[156] = UInt8(ascii: "5")
        XCTAssertThrowsError(try UstarHeader.parse(directory))
        var gnu = block
        gnu.replaceSubrange(257..<265, with: Array("ustar  \0".utf8))
        XCTAssertThrowsError(try UstarHeader.parse(gnu))
        var corrupt = block
        corrupt[148] = UInt8(ascii: "7")
        XCTAssertThrowsError(try UstarHeader.parse(corrupt))
    }

    func testWriterOutputReadsBackWithAlignedOffsets() throws {
        let directory = try makeTemporaryDirectory()

        // An odd-sized member larger than the copy chunk, plus small ones
        let largeSize = (1 << 20) + 777
        var large = Data(count: largeSize)
        for index in 0..<largeSize { large[index] = UInt8((index * 31 + 7) & 0xFF) }
        let movieURL = directory.appendingPathComponent("take.mp4")
        try large.write(to: movieURL)
        let plateURL = directory.appendingPathComponent("plate.jpg")
        try Data("plate bytes".utf8).write(to: plateURL)
        let trackURL = directory.appendingPathComponent("movie.pose.json")
        try Data("{}".utf8).write(to: trackURL)

        let manifest = CaptureManifest(kind: .stillcamera, sessionId: "7c1d1a2e-1111-4a4a-9b9b-0123456789ab",
                                       createdUtc: CaptureManifest.makeCreatedUtc())
        let archiveURL = directory.appendingPathComponent("take.stillcamera")
        try CaptureArchiveWriter.write(to: archiveURL, manifest: manifest,
                                       memberFiles: [.movie: movieURL, .plateImage: plateURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".take.stillcamera.tmp").path))

        let reader = try CaptureArchiveReader(url: archiveURL)
        XCTAssertEqual(reader.members.map(\.name), ["capture.json", "plate.jpg", "movie.mp4"])
        XCTAssertEqual(reader.members[0].dataOffset, 512)
        for member in reader.members {
            XCTAssertEqual(member.dataOffset % 512, 0, "\(member.name) is not block aligned")
        }
        XCTAssertEqual(reader.members[2].size, UInt64(largeSize))
        XCTAssertEqual(try reader.readMember(named: "movie.mp4"), large)
        XCTAssertEqual(try reader.readMember(named: "plate.jpg"), Data("plate bytes".utf8))

        let readManifest = try reader.readManifest()
        XCTAssertEqual(readManifest.kind, .stillcamera)
        XCTAssertEqual(readManifest.members[.movie], "movie.mp4")
        XCTAssertEqual(readManifest.members[.plateImage], "plate.jpg")
        XCTAssertEqual(reader.member(for: .movie, in: readManifest)?.size, UInt64(largeSize))

        // A kind the extension disagrees with is refused by the writer, and a
        // missing required member before anything is written
        XCTAssertThrowsError(try CaptureArchiveWriter.write(
            to: directory.appendingPathComponent("wrong.trackcamera"), manifest: manifest, memberFiles: [.movie: movieURL]))
        XCTAssertThrowsError(try CaptureArchiveWriter.write(
            to: directory.appendingPathComponent("short.stillcamera"), manifest: manifest, memberFiles: [.plateImage: plateURL]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("short.stillcamera").path))

        // A renamed archive is refused on the kind
        let renamed = directory.appendingPathComponent("take.trackcamera")
        try FileManager.default.moveItem(at: archiveURL, to: renamed)
        XCTAssertThrowsError(try CaptureArchiveReader(url: renamed).readManifest())

        // Something that is not a tar at all
        let text = directory.appendingPathComponent("text.stillphoto")
        try Data("not a tar at all".utf8).write(to: text)
        XCTAssertThrowsError(try CaptureArchiveReader(url: text))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CaptureArchiveTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
