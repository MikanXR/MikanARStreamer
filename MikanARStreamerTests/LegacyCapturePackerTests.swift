import CoreVideo
import simd
import XCTest

final class LegacyCapturePackerTests: XCTestCase {

    private let phoneSession = "7c1d1a2e-1111-4a4a-9b9b-0123456789ab"
    private let otherSession = "7c1d1a2e-2222-4a4a-9b9b-0123456789ab"

    func testPoseSpaceRule() {
        XCTAssertEqual(LegacyCapturePacker.poseSpace(forSessionId: "0123456789abcdef0123456789abcdef"), .stage)
        XCTAssertEqual(LegacyCapturePacker.poseSpace(forSessionId: phoneSession), .arkitWorld)
        XCTAssertEqual(LegacyCapturePacker.poseSpace(forSessionId: "take_20260915"), .arkitWorld)
    }

    func testLooseTakesPackToTheirKinds() throws {
        let directory = try makeTemporaryDirectory()

        // A LiDAR movie take with a marker photo
        try write("trk.mp4", in: directory)
        try writeTrack("trk.pose.json", in: directory, session: phoneSession, frames: 3, depth: true)
        try write("trk.depth.bin", in: directory, bytes: 3 * 4 * 3 * 2)
        try write("trk.conf.bin", in: directory, bytes: 3 * 4 * 3)
        try write("trk_marker.jpg", in: directory)
        try writeTrack("trk_marker.pose.json", in: directory, session: phoneSession, frames: 1, depth: false)

        // A photo with its one-frame track
        try write("photo.jpg", in: directory)
        try writeTrack("photo.pose.json", in: directory, session: phoneSession, frames: 1, depth: false)

        // A movie whose marker take came from another session
        try write("mixed.mp4", in: directory)
        try writeTrack("mixed.pose.json", in: directory, session: phoneSession, frames: 2, depth: false)
        try write("mixed_marker.jpg", in: directory)
        try writeTrack("mixed_marker.pose.json", in: directory, session: otherSession, frames: 1, depth: false)

        // Raw media stays, and a stale working directory goes
        try write("raw.mp4", in: directory)
        try write("plain.jpg", in: directory)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("stale.capture"), withIntermediateDirectories: true)

        LegacyCapturePacker.removeStaleWorkingDirectories(in: directory)
        let archives = LegacyCapturePacker.packLooseCaptures(in: directory)
        XCTAssertEqual(Set(archives.map(\.lastPathComponent)),
                       ["trk.trackcamera", "photo.stillphoto", "mixed.trackcamera", "mixed_marker.stillphoto"])

        let track = try CaptureArchiveReader(url: directory.appendingPathComponent("trk.trackcamera"))
        let trackManifest = try track.readManifest()
        XCTAssertEqual(trackManifest.sessionId, phoneSession)
        XCTAssertEqual(trackManifest.poseSpace, .arkitWorld)
        XCTAssertEqual(trackManifest.members[.movie], "movie.mp4")
        XCTAssertEqual(trackManifest.members[.moviePose], "movie.pose.json")
        XCTAssertEqual(trackManifest.members[.depth], "movie.depth.bin")
        XCTAssertEqual(trackManifest.members[.confidence], "movie.conf.bin")
        XCTAssertEqual(trackManifest.members[.markerImage], "marker.jpg")
        XCTAssertEqual(trackManifest.members[.markerPose], "marker.pose.json")
        XCTAssertEqual(track.member(for: .depth, in: trackManifest)?.size, 72)

        let photo = try CaptureArchiveReader(url: directory.appendingPathComponent("photo.stillphoto")).readManifest()
        XCTAssertEqual(photo.members[.plateImage], "plate.jpg")
        XCTAssertNil(photo.members[.markerImage])

        let mixed = try CaptureArchiveReader(url: directory.appendingPathComponent("mixed.trackcamera")).readManifest()
        XCTAssertNil(mixed.members[.markerImage], "a marker from another session is left out")
        let orphanMarker = try CaptureArchiveReader(url: directory.appendingPathComponent("mixed_marker.stillphoto")).readManifest()
        XCTAssertEqual(orphanMarker.sessionId, otherSession)

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(remaining, ["trk.trackcamera", "photo.stillphoto", "mixed.trackcamera", "mixed_marker.stillphoto",
                                   "raw.mp4", "plain.jpg"])

        // A second pass finds nothing loose
        XCTAssertEqual(LegacyCapturePacker.packLooseCaptures(in: directory), [])
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyCapturePackerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func write(_ name: String, in directory: URL, bytes: Int = 16) throws {
        try Data(repeating: 0x5A, count: bytes).write(to: directory.appendingPathComponent(name))
    }

    private func writeTrack(_ name: String, in directory: URL, session: String, frames: Int, depth: Bool) throws {
        let writer = PoseTrackWriter(sessionId: session, imageWidth: 64, imageHeight: 48)
        if depth { writer.setDepthRecordSize(width: 4, height: 3) }
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1, 1, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        let buffer = try XCTUnwrap(pixelBuffer)
        for index in 0..<frames {
            writer.append(CapturedFrame(
                frameSeq: UInt32(index),
                captureTimestampUs: 1000 + UInt64(index) * 33_333,
                colorPixelBuffer: buffer,
                transform: matrix_identity_float4x4,
                intrinsics: simd_float3x3(diagonal: SIMD3<Float>(50, 50, 1)),
                imageResolution: CGSize(width: 64, height: 48)))
        }
        try writer.write(to: directory.appendingPathComponent(name))
    }
}
