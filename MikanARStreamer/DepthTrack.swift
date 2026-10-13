import CoreVideo
import Foundation

// MARK: - Depth frame

/// One LiDAR depth frame copied out of ARKit's pixel buffers: depth in whole
/// millimetres and the matching confidence, both row-major with no row padding.
///
/// Copied rather than retained so the frame it came from can be released on
/// ARKit's thread. A copy is about 150 KB, which is nothing next to the colour
/// buffer the same frame carries.
struct DepthFrame: Sendable {
    let width: Int
    let height: Int
    /// 0 where the sensor reported nothing, or where the value did not fit.
    let depthMillimetres: [UInt16]
    /// ARKit's confidence: 0 low, 1 medium, 2 high.
    let confidence: [UInt8]

    init(width: Int, height: Int, depthMillimetres: [UInt16], confidence: [UInt8]) {
        self.width = width
        self.height = height
        self.depthMillimetres = depthMillimetres
        self.confidence = confidence
    }

    /// Convert ARKit's `DepthFloat32` metres and `OneComponent8` confidence
    /// buffers. Returns nil when either buffer has the wrong format or the two
    /// disagree on size, so a frame that cannot be trusted is recorded as
    /// missing rather than as zeros that look like real data.
    init?(depthMap: CVPixelBuffer, confidenceMap: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidenceMap) == kCVPixelFormatType_OneComponent8 else {
            return nil
        }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        guard width > 0, height > 0,
              CVPixelBufferGetWidth(confidenceMap) == width,
              CVPixelBufferGetHeight(confidenceMap) == height else {
            return nil
        }

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        CVPixelBufferLockBaseAddress(confidenceMap, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
        }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap),
              let confidenceBase = CVPixelBufferGetBaseAddress(confidenceMap) else {
            return nil
        }

        // Rows are walked by bytesPerRow because both buffers may be padded to
        // an alignment wider than the image.
        let depthStride = CVPixelBufferGetBytesPerRow(depthMap)
        let confidenceStride = CVPixelBufferGetBytesPerRow(confidenceMap)

        var depth = [UInt16](repeating: 0, count: width * height)
        var confidence = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let depthRow = depthBase.advanced(by: row * depthStride).assumingMemoryBound(to: Float.self)
            let confidenceRow = confidenceBase.advanced(by: row * confidenceStride).assumingMemoryBound(to: UInt8.self)
            let out = row * width
            for col in 0..<width {
                depth[out + col] = DepthFrame.millimetres(fromMetres: depthRow[col])
                confidence[out + col] = confidenceRow[col]
            }
        }

        self.init(width: width, height: height, depthMillimetres: depth, confidence: confidence)
    }

    /// Metres to whole millimetres, with anything the sensor could not measure
    /// (NaN, infinity, non-positive) and anything past the uint16 range folded
    /// to the invalid value 0.
    static func millimetres(fromMetres metres: Float) -> UInt16 {
        guard metres.isFinite, metres > 0 else { return 0 }
        let rounded = (metres * 1000).rounded()
        guard rounded >= 1, rounded <= Float(UInt16.max) else { return 0 }
        return UInt16(rounded)
    }
}

// MARK: - Sidecar layout

/// The two binary sidecars written beside a movie that recorded LiDAR depth.
///
/// `<stem>.depth.bin` is one `width * height` block of little-endian uint16
/// millimetres per written movie frame, and `<stem>.conf.bin` one block of
/// uint8 confidence per frame, in the same order. Record index equals the
/// index into the pose track's `frames`, which is what ties a depth block to
/// its pose and its movie frame. The pose track carries the width, height,
/// and unit, so neither binary has a header.
enum DepthTrack {
    static let depthSuffix = ".depth.bin"
    static let confidenceSuffix = ".conf.bin"
    /// The size of one depth unit in millimetres, as the pose track reports it.
    static let unitMillimetres = 1.0

    static func depthSidecarURL(for mediaURL: URL) -> URL {
        sidecarURL(for: mediaURL, suffix: depthSuffix)
    }

    static func confidenceSidecarURL(for mediaURL: URL) -> URL {
        sidecarURL(for: mediaURL, suffix: confidenceSuffix)
    }

    /// Same construction as `PoseTrack.sidecarURL`: path components, not
    /// `appendingPathExtension`, so the multi-dot suffix survives.
    private static func sidecarURL(for mediaURL: URL, suffix: String) -> URL {
        let baseName = mediaURL.deletingPathExtension().lastPathComponent
        return mediaURL.deletingLastPathComponent().appendingPathComponent("\(baseName)\(suffix)")
    }
}

enum DepthTrackWriterError: Error, LocalizedError {
    case sizeMismatch(expected: (Int, Int), actual: (Int, Int))

    var errorDescription: String? {
        switch self {
        case .sizeMismatch(let expected, let actual):
            return "Depth frame is \(actual.0)x\(actual.1), track is \(expected.0)x\(expected.1)"
        }
    }
}

/// What a finished depth track holds, for the pose track header and the reply.
struct DepthTrackSummary: Sendable {
    let depthURL: URL
    let confidenceURL: URL
    let width: Int
    let height: Int
    /// Records that carried a real depth frame.
    let framesWritten: Int
    /// Records written as zeros because the movie frame had no depth.
    let framesMissing: Int
}

// MARK: - Writer

/// Streams depth records to the two sidecars as frames arrive.
///
/// Records are written straight to disk rather than accumulated: a minute at
/// 60 fps is over half a gigabyte, which the phone must not hold in memory.
/// The files are not created until the first real depth frame fixes the
/// record size. Frames that pass before then are remembered as a count and
/// written as zero records at that point, so record index stays equal to pose
/// index however late the sensor starts delivering. A track that never sees a
/// depth frame writes no files at all.
///
/// Not thread safe. The movie recorder owns one on its serial queue.
final class DepthTrackWriter {
    let depthURL: URL
    let confidenceURL: URL

    private var width = 0
    private var height = 0
    private var depthHandle: FileHandle?
    private var confidenceHandle: FileHandle?
    private var framesWritten = 0
    private var framesMissing = 0

    init(depthURL: URL, confidenceURL: URL) {
        self.depthURL = depthURL
        self.confidenceURL = confidenceURL
    }

    /// Whether the files exist yet, which is the same as whether any real
    /// depth frame has been appended.
    var isOpen: Bool { depthHandle != nil }
    var recordWidth: Int { width }
    var recordHeight: Int { height }
    var recordCount: Int { framesWritten + framesMissing }

    /// Append one record. A nil frame, or one whose size does not match the
    /// track, becomes a zero record so the index stays in lockstep with the
    /// pose track. A size mismatch is reported so the caller can log it once.
    func append(_ frame: DepthFrame?) throws {
        guard let frame else {
            try appendMissing()
            return
        }

        if !isOpen {
            try open(width: frame.width, height: frame.height)
        }

        guard frame.width == width, frame.height == height else {
            try appendMissing()
            throw DepthTrackWriterError.sizeMismatch(expected: (width, height), actual: (frame.width, frame.height))
        }

        try write(depth: frame.depthMillimetres, confidence: frame.confidence)
        framesWritten += 1
    }

    /// Close the files and report what was written, or nil when no depth frame
    /// ever arrived and there is nothing on disk.
    func finish() throws -> DepthTrackSummary? {
        guard isOpen else { return nil }
        try depthHandle?.close()
        try confidenceHandle?.close()
        depthHandle = nil
        confidenceHandle = nil
        return DepthTrackSummary(
            depthURL: depthURL,
            confidenceURL: confidenceURL,
            width: width,
            height: height,
            framesWritten: framesWritten,
            framesMissing: framesMissing
        )
    }

    /// Close and delete whatever was written, for a recording that is discarded.
    func cancel() {
        try? depthHandle?.close()
        try? confidenceHandle?.close()
        depthHandle = nil
        confidenceHandle = nil
        try? FileManager.default.removeItem(at: depthURL)
        try? FileManager.default.removeItem(at: confidenceURL)
    }

    // MARK: - Private

    private func open(width: Int, height: Int) throws {
        self.width = width
        self.height = height

        let manager = FileManager.default
        // A retried take name must not append to the previous attempt's files.
        try? manager.removeItem(at: depthURL)
        try? manager.removeItem(at: confidenceURL)
        guard manager.createFile(atPath: depthURL.path, contents: nil),
              manager.createFile(atPath: confidenceURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        depthHandle = try FileHandle(forWritingTo: depthURL)
        confidenceHandle = try FileHandle(forWritingTo: confidenceURL)

        // The frames that passed before the sensor delivered are now sized.
        let pending = framesMissing
        if pending > 0 {
            let depthZeros = [UInt16](repeating: 0, count: width * height)
            let confidenceZeros = [UInt8](repeating: 0, count: width * height)
            for _ in 0..<pending {
                try write(depth: depthZeros, confidence: confidenceZeros)
            }
        }
    }

    private func appendMissing() throws {
        framesMissing += 1
        guard isOpen else { return }
        try write(
            depth: [UInt16](repeating: 0, count: width * height),
            confidence: [UInt8](repeating: 0, count: width * height))
    }

    private func write(depth: [UInt16], confidence: [UInt8]) throws {
        guard let depthHandle, let confidenceHandle else { return }
        // Little-endian on every Apple platform, so the array's bytes go out as
        // they are. A reader on a big-endian host would need to swap.
        let depthData = depth.withUnsafeBufferPointer { Data(buffer: $0) }
        try depthHandle.write(contentsOf: depthData)
        try confidenceHandle.write(contentsOf: Data(confidence))
    }
}
