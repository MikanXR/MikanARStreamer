import XCTest
import CoreVideo
import simd

final class PoseTrackTests: XCTestCase {

    // MARK: - Helpers

    /// A 4x4 with every element distinct, so a transposed read cannot pass by
    /// coincidence. Element at mathematical [row, col] is `row * 10 + col`.
    private static func distinctMatrix() -> simd_float4x4 {
        var m = simd_float4x4(0)
        for row in 0..<4 {
            for col in 0..<4 {
                m[col, row] = Float(row * 10 + col)
            }
        }
        return m
    }

    private static func intrinsics(fx: Float, fy: Float, cx: Float, cy: Float) -> simd_float3x3 {
        simd_float3x3(columns: (
            SIMD3<Float>(fx, 0, 0),
            SIMD3<Float>(0, fy, 0),
            SIMD3<Float>(cx, cy, 1)
        ))
    }

    /// A 1x1 pixel buffer: the writer never reads pixels, but CapturedFrame needs one.
    private static func placeholderPixelBuffer() -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1, 1, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        return pixelBuffer!
    }

    private static func frame(timestampUs: UInt64, transform: simd_float4x4 = simd_float4x4(1)) -> CapturedFrame {
        CapturedFrame(
            frameSeq: UInt32(truncatingIfNeeded: timestampUs),
            captureTimestampUs: timestampUs,
            colorPixelBuffer: placeholderPixelBuffer(),
            transform: transform,
            intrinsics: intrinsics(fx: 1450, fy: 1451, cx: 960, cy: 720),
            imageResolution: CGSize(width: 1920, height: 1440)
        )
    }

    private static func readBigEndianFloat(_ bytes: Data, at offset: Int) -> Float {
        var bits: UInt32 = 0
        for i in 0..<4 {
            bits = (bits << 8) | UInt32(bytes[bytes.startIndex + offset + i])
        }
        return Float(bitPattern: bits)
    }

    // MARK: - Round trip

    func testEncodeDecodeRoundTrip() throws {
        let writer = PoseTrackWriter(sessionId: "session-abc", imageWidth: 1920, imageHeight: 1440)
        writer.append(Self.frame(timestampUs: 5_000_000, transform: Self.distinctMatrix()))
        writer.append(Self.frame(timestampUs: 5_033_333))
        XCTAssertEqual(writer.frameCount, 2)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PoseTrackTests-\(UUID().uuidString).pose.json")
        defer { try? FileManager.default.removeItem(at: url) }
        try writer.write(to: url)

        let data = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(PoseTrack.self, from: data)

        XCTAssertEqual(decoded.format, PoseTrack.formatName)
        XCTAssertEqual(decoded.version, PoseTrack.currentVersion)
        XCTAssertEqual(decoded.sessionId, "session-abc")
        XCTAssertEqual(decoded.imageWidth, 1920)
        XCTAssertEqual(decoded.imageHeight, 1440)
        XCTAssertEqual(decoded.firstCaptureTimestampUs, 5_000_000)
        XCTAssertEqual(decoded.frames.count, 2)
        XCTAssertEqual(decoded.frames[0].transform, rowMajorElements(Self.distinctMatrix()))
        XCTAssertEqual(decoded.frames[0].fx, 1450)
        XCTAssertEqual(decoded.frames[0].fy, 1451)
        XCTAssertEqual(decoded.frames[0].cx, 960)
        XCTAssertEqual(decoded.frames[0].cy, 720)
        XCTAssertEqual(decoded.frames[1].transform.count, 16)
    }

    /// The keys are the contract with the editor's reader, so they are checked
    /// as literal text rather than through the same CodingKeys that wrote them.
    func testJSONUsesSnakeCaseKeys() throws {
        let writer = PoseTrackWriter(sessionId: "s", imageWidth: 640, imageHeight: 480)
        writer.append(Self.frame(timestampUs: 1_000))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PoseTrackTests-\(UUID().uuidString).pose.json")
        defer { try? FileManager.default.removeItem(at: url) }
        try writer.write(to: url)

        let text = try String(contentsOf: url, encoding: .utf8)
        for key in ["\"format\"", "\"version\"", "\"session_id\"", "\"image_width\"", "\"image_height\"",
                    "\"first_capture_timestamp_us\"", "\"frames\"", "\"time_us\"", "\"capture_timestamp_us\"",
                    "\"transform\"", "\"fx\"", "\"fy\"", "\"cx\"", "\"cy\""] {
            XCTAssertTrue(text.contains(key), "missing key \(key) in\n\(text)")
        }
        XCTAssertTrue(text.contains("\"mikan-pose-track\""))
        XCTAssertTrue(text.contains("\"version\" : 2"))
        XCTAssertFalse(text.contains("sessionId"), "camelCase key leaked into the JSON")
        for key in ["\"depth_width\"", "\"depth_height\"", "\"depth_unit_mm\""] {
            XCTAssertFalse(text.contains(key), "a track without depth must not carry \(key)")
        }
    }

    // MARK: - Depth header

    /// The depth keys appear only once the recorder declares a record size,
    /// and then describe the binary sidecars' layout.
    func testDepthHeaderIsWrittenWhenDeclared() throws {
        let writer = PoseTrackWriter(sessionId: "s", imageWidth: 1920, imageHeight: 1440)
        writer.append(Self.frame(timestampUs: 1_000))
        XCTAssertFalse(writer.track().hasDepthTrack)

        writer.setDepthRecordSize(width: 256, height: 192)
        let track = writer.track()
        XCTAssertTrue(track.hasDepthTrack)
        XCTAssertEqual(track.depthWidth, 256)
        XCTAssertEqual(track.depthHeight, 192)
        XCTAssertEqual(track.depthUnitMm, 1)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PoseTrackTests-\(UUID().uuidString).pose.json")
        defer { try? FileManager.default.removeItem(at: url) }
        try writer.write(to: url)

        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("\"depth_width\" : 256"), text)
        XCTAssertTrue(text.contains("\"depth_height\" : 192"), text)
        XCTAssertTrue(text.contains("\"depth_unit_mm\" : 1"), text)

        let decoded = try JSONDecoder().decode(PoseTrack.self, from: Data(contentsOf: url))
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.depthWidth, 256)
    }

    /// A version 1 track, which has no depth keys, still decodes.
    func testVersionOneTrackDecodes() throws {
        let json = """
        {"format": "mikan-pose-track", "version": 1, "session_id": "s",
         "image_width": 4, "image_height": 3, "first_capture_timestamp_us": 5,
         "frames": [{"time_us": 0, "capture_timestamp_us": 5,
                     "transform": [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1],
                     "fx": 1, "fy": 1, "cx": 2, "cy": 1.5}]}
        """
        let decoded = try JSONDecoder().decode(PoseTrack.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.version, 1)
        XCTAssertFalse(decoded.hasDepthTrack)
        XCTAssertNil(decoded.depthUnitMm)
        XCTAssertEqual(decoded.frames.count, 1)
    }

    // MARK: - Rebasing

    func testFirstFrameDefinesTimeZero() {
        let writer = PoseTrackWriter(sessionId: "s", imageWidth: 640, imageHeight: 480)
        writer.append(Self.frame(timestampUs: 123_456_789))
        writer.append(Self.frame(timestampUs: 123_490_122))
        writer.append(Self.frame(timestampUs: 123_523_455))

        let track = writer.track()
        XCTAssertEqual(track.firstCaptureTimestampUs, 123_456_789)
        XCTAssertEqual(track.frames.map(\.timeUs), [0, 33_333, 66_666])
        XCTAssertEqual(track.frames.map(\.captureTimestampUs), [123_456_789, 123_490_122, 123_523_455])
    }

    func testEmptyTrackHasZeroOrigin() {
        let writer = PoseTrackWriter(sessionId: "s", imageWidth: 640, imageHeight: 480)
        let track = writer.track()
        XCTAssertEqual(track.frameCountForTest, 0)
        XCTAssertEqual(track.firstCaptureTimestampUs, 0)
    }

    // MARK: - Matrix order

    /// The hand-built expectation: element [row, col] read as `m[col, row]`,
    /// rows outer. With `distinctMatrix` that is 0, 1, 2, 3, 10, 11, ...
    func testRowMajorElementsOrder() {
        let m = Self.distinctMatrix()
        let expected: [Float] = [
            m[0, 0], m[1, 0], m[2, 0], m[3, 0],
            m[0, 1], m[1, 1], m[2, 1], m[3, 1],
            m[0, 2], m[1, 2], m[2, 2], m[3, 2],
            m[0, 3], m[1, 3], m[2, 3], m[3, 3]
        ]
        XCTAssertEqual(rowMajorElements(m), expected)
        XCTAssertEqual(rowMajorElements(m), [0, 1, 2, 3, 10, 11, 12, 13, 20, 21, 22, 23, 30, 31, 32, 33])
    }

    /// The sidecar must carry the same float sequence the live stream does, so
    /// this drives the real packetizer and reads the transform back out of the
    /// RTP header extension. Layout: 12-byte RTP header, 4-byte extension
    /// header, 2-byte element header, frameSeq(4), captureTimestampUs(8), then
    /// the 16 transform floats big-endian, then fx, fy, cx, cy.
    func testRowMajorElementsMatchPacketizer() throws {
        let m = Self.distinctMatrix()
        let pose = RTPPose(
            transform: m,
            intrinsics: Self.intrinsics(fx: 1450, fy: 1451, cx: 960, cy: 720),
            imageResolution: CGSize(width: 1920, height: 1440)
        )
        let packetizer = H264RTPPacketizer()
        let nal = NALUnit(data: Data([0x65, 0x88, 0x84]), type: 5)
        let packets = packetizer.packetizeRTP(nalUnits: [nal], frameSeq: 7, timestampUs: 1, pose: pose)
        let packet = try XCTUnwrap(packets.first)

        let transformOffset = 12 + 4 + 2 + 4 + 8
        var wire: [Float] = []
        for i in 0..<16 {
            wire.append(Self.readBigEndianFloat(packet, at: transformOffset + i * 4))
        }
        XCTAssertEqual(wire, rowMajorElements(m))

        let intrinsicsOffset = transformOffset + 16 * 4
        let k = pinholeIntrinsics(pose.intrinsics)
        XCTAssertEqual(Self.readBigEndianFloat(packet, at: intrinsicsOffset), k.fx)
        XCTAssertEqual(Self.readBigEndianFloat(packet, at: intrinsicsOffset + 4), k.fy)
        XCTAssertEqual(Self.readBigEndianFloat(packet, at: intrinsicsOffset + 8), k.cx)
        XCTAssertEqual(Self.readBigEndianFloat(packet, at: intrinsicsOffset + 12), k.cy)
    }

    func testPinholeIntrinsics() {
        let k = pinholeIntrinsics(Self.intrinsics(fx: 1, fy: 2, cx: 3, cy: 4))
        XCTAssertEqual(k.fx, 1)
        XCTAssertEqual(k.fy, 2)
        XCTAssertEqual(k.cx, 3)
        XCTAssertEqual(k.cy, 4)
    }

    // MARK: - Sidecar path

    func testSidecarURL() {
        let movie = URL(fileURLWithPath: "/tmp/Documents/take.mp4")
        XCTAssertEqual(PoseTrack.sidecarURL(for: movie).path, "/tmp/Documents/take.pose.json")

        let photo = URL(fileURLWithPath: "/tmp/Documents/take_20260101_120000_marker.jpg")
        XCTAssertEqual(
            PoseTrack.sidecarURL(for: photo).path,
            "/tmp/Documents/take_20260101_120000_marker.pose.json")
    }
}

private extension PoseTrack {
    var frameCountForTest: Int { frames.count }
}
