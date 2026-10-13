import Foundation
import simd

// MARK: - Sidecar document

/// One frame of a pose track: where the camera was when the frame in the
/// matching media file was captured, and the pinhole intrinsics that frame was
/// captured with.
struct PoseTrackFrame: Codable, Sendable {
    /// Microseconds since the first frame of the track, so a movie's frames read
    /// as presentation times from zero regardless of when the device booted.
    let timeUs: UInt64
    /// The raw ARKit capture timestamp the frame arrived with, kept so a frame
    /// can still be correlated with the live stream's RTP header extension.
    let captureTimestampUs: UInt64
    /// Camera-to-world transform, 16 floats in row-major order (rows outer,
    /// columns inner), the same element order the RTP header extension carries.
    let transform: [Float]
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float

    enum CodingKeys: String, CodingKey {
        case timeUs = "time_us"
        case captureTimestampUs = "capture_timestamp_us"
        case transform
        case fx
        case fy
        case cx
        case cy
    }
}

/// The `<basename>.pose.json` sidecar written next to a recorded movie or a
/// captured photo. It carries what the RTP header extension carries for the
/// live stream, so the editor can treat a file on disk like a stream that
/// already happened.
struct PoseTrack: Codable, Sendable {
    static let formatName = "mikan-pose-track"
    /// Version 2 added the optional depth header. The frame records are
    /// unchanged, so a version 1 reader that ignores unknown keys still reads
    /// the track, and a version 2 track without depth sidecars reads as a
    /// version 1 track with a different number in it.
    static let currentVersion = 2

    let format: String
    let version: Int
    /// The ARKit world origin these poses are expressed in. Poses from two
    /// tracks with different ids do not share a coordinate frame.
    let sessionId: String
    let imageWidth: Int
    let imageHeight: Int
    /// The capture timestamp every frame's `timeUs` is measured from.
    let firstCaptureTimestampUs: UInt64
    /// Present only when `<stem>.depth.bin` and `<stem>.conf.bin` were written
    /// beside the movie: the size of one record in those files, and the size
    /// of one depth unit in millimetres. Record index equals frame index.
    let depthWidth: Int?
    let depthHeight: Int?
    let depthUnitMm: Double?
    let frames: [PoseTrackFrame]

    var hasDepthTrack: Bool { depthWidth != nil && depthHeight != nil }

    enum CodingKeys: String, CodingKey {
        case format
        case version
        case sessionId = "session_id"
        case imageWidth = "image_width"
        case imageHeight = "image_height"
        case firstCaptureTimestampUs = "first_capture_timestamp_us"
        case depthWidth = "depth_width"
        case depthHeight = "depth_height"
        case depthUnitMm = "depth_unit_mm"
        case frames
    }

    /// The sidecar path for a media file: `take.mp4` maps to `take.pose.json`
    /// in the same directory. Built from the path components rather than
    /// `appendingPathExtension`, so a multi-dot suffix cannot be misread as two
    /// extensions.
    static func sidecarURL(for mediaURL: URL) -> URL {
        let baseName = mediaURL.deletingPathExtension().lastPathComponent
        return mediaURL.deletingLastPathComponent().appendingPathComponent("\(baseName).pose.json")
    }
}

// MARK: - Writer

/// Accumulates frames into a ``PoseTrack`` and writes the sidecar.
///
/// Not thread safe. The recorder owns one on its serial queue and the photo
/// path builds one, appends once, and writes it on the calling thread.
final class PoseTrackWriter {
    let sessionId: String
    let imageWidth: Int
    let imageHeight: Int

    private var firstCaptureTimestampUs: UInt64?
    private var frames: [PoseTrackFrame] = []
    private var depthWidth: Int?
    private var depthHeight: Int?

    init(sessionId: String, imageWidth: Int, imageHeight: Int) {
        self.sessionId = sessionId
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }

    var frameCount: Int { frames.count }

    /// Declare the depth sidecars' record size. Set once the recorder knows
    /// it, which is after the first depth frame rather than at start, and
    /// left unset for a track with no depth beside it.
    func setDepthRecordSize(width: Int, height: Int) {
        depthWidth = width
        depthHeight = height
    }

    /// Record a frame's pose. The first frame appended defines time zero for the
    /// track. Timestamps come from ARKit's monotonic clock so a later frame is
    /// never earlier than the first; the clamp only keeps an ordering bug from
    /// wrapping to a huge unsigned value.
    func append(_ frame: CapturedFrame) {
        let first = firstCaptureTimestampUs ?? frame.captureTimestampUs
        firstCaptureTimestampUs = first

        let intrinsics = pinholeIntrinsics(frame.intrinsics)
        frames.append(PoseTrackFrame(
            timeUs: frame.captureTimestampUs > first ? frame.captureTimestampUs - first : 0,
            captureTimestampUs: frame.captureTimestampUs,
            transform: rowMajorElements(frame.transform),
            fx: intrinsics.fx,
            fy: intrinsics.fy,
            cx: intrinsics.cx,
            cy: intrinsics.cy
        ))
    }

    /// The track as it stands, without writing it.
    func track() -> PoseTrack {
        PoseTrack(
            format: PoseTrack.formatName,
            version: PoseTrack.currentVersion,
            sessionId: sessionId,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            firstCaptureTimestampUs: firstCaptureTimestampUs ?? 0,
            depthWidth: depthWidth,
            depthHeight: depthHeight,
            depthUnitMm: depthWidth != nil ? DepthTrack.unitMillimetres : nil,
            frames: frames
        )
    }

    /// Write the track as JSON, atomically so a reader never sees a partial file.
    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(track())
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Matrix helpers

/// The 16 elements of a transform in row-major order: rows outer, columns inner.
///
/// `simd_float4x4` is column-major, and its subscript `m[a, b]` reads
/// `columns[a][b]`, which is the element at row b, column a. The mathematical
/// element at [row, col] is therefore `m[col, row]`. This is the order
/// `H264RTPPacketizer.makeExtensionPayload` writes the transform on the wire,
/// so a track and a stream describe the same pose with the same float sequence.
func rowMajorElements(_ m: simd_float4x4) -> [Float] {
    var elements: [Float] = []
    elements.reserveCapacity(16)
    for row in 0..<4 {
        for col in 0..<4 {
            elements.append(m[col, row])
        }
    }
    return elements
}

/// The pinhole parameters of an ARKit intrinsics matrix.
///
/// The matrix is `[fx 0 cx; 0 fy cy; 0 0 1]`, stored column-major, so
/// `columns.0 = (fx, 0, 0)`, `columns.1 = (0, fy, 0)` and `columns.2 = (cx, cy, 1)`.
func pinholeIntrinsics(_ k: simd_float3x3) -> (fx: Float, fy: Float, cx: Float, cy: Float) {
    (fx: k.columns.0.x, fy: k.columns.1.y, cx: k.columns.2.x, cy: k.columns.2.y)
}
