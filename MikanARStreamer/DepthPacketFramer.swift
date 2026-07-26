import Foundation
import VideoToolbox

// MARK: - Wire protocol constants

private let DepthPacketMagic: UInt16 = 0xAD01
private let DepthPacketVersion: UInt8 = 2
private let DepthPacketType: UInt8 = 1  // DEPTH
private let FragmentHeaderSize = 20      // bytes
private let MaxPayloadPerFragment = 1200 // bytes

/// Assembles depth + confidence pixel buffers into wire-format UDP fragments.
///
/// The output matches the Wire Protocol Reference for the depth channel
/// (`basePort+1`): each returned `Data` element is one UDP datagram consisting of
/// a 20-byte fragment header followed by a chunk of the RVL + RLE payload.
public struct DepthPacketFramer {

    // MARK: - Public API

    /// Build an array of UDP datagrams for a single depth frame.
    ///
    /// - Parameters:
    ///   - frameSeq: Monotonically increasing sequence number (shared with video/pose).
    ///   - timestampUs: Capture timestamp in microseconds.
    ///   - depthPixelBuffer: Depth map (`kCVPixelFormatType_DepthFloat32`, meters).
    ///   - confidencePixelBuffer: Confidence map (`kCVPixelFormatType_OneComponent8`,
    ///     values 0/1/2). When `nil`, every pixel is synthesized as `2` (high
    ///     confidence) so that downstream consumers treat the entire depth map as
    ///     trustworthy — this is the convention when the device provides depth but
    ///     no per-pixel confidence estimate.
    ///   - mattePixelBuffer: Person-segmentation matte (`kCVPixelFormatType_OneComponent8`,
    ///     device-dependent native resolution). When non-`nil`, it is nearest-neighbor
    ///     resampled to the depth grid, normalized to a 0/1 stencil, RLE-compressed, and
    ///     appended as the v2 matte section. When `nil`, the matte section is written with
    ///     `matteLen = 0` and no bytes.
    /// - Returns: Array of `Data`, each ready to be sent as one UDP datagram.
    public static func buildDepthPackets(
        frameSeq: UInt32,
        timestampUs: UInt64,
        depthPixelBuffer: CVPixelBuffer,
        confidencePixelBuffer: CVPixelBuffer?,
        mattePixelBuffer: CVPixelBuffer? = nil
    ) -> [Data] {
        buildDepthPacketsWithStats(
            frameSeq: frameSeq,
            timestampUs: timestampUs,
            depthPixelBuffer: depthPixelBuffer,
            confidencePixelBuffer: confidencePixelBuffer,
            mattePixelBuffer: mattePixelBuffer
        ).packets
    }

    /// Result of framing a depth frame, including RVL compression telemetry (A13).
    public struct DepthPacketResult: Sendable {
        /// UDP datagrams ready to send.
        public let packets: [Data]
        /// Uncompressed depth plane size in bytes (pixelCount × 2, UInt16 mm).
        public let rawDepthBytes: Int
        /// RVL-compressed depth size in bytes (excludes confidence + headers).
        public let compressedDepthBytes: Int
    }

    /// Same as ``buildDepthPackets(frameSeq:timestampUs:depthPixelBuffer:confidencePixelBuffer:)``
    /// but also reports raw vs. RVL-compressed depth byte counts for the stats overlay.
    public static func buildDepthPacketsWithStats(
        frameSeq: UInt32,
        timestampUs: UInt64,
        depthPixelBuffer: CVPixelBuffer,
        confidencePixelBuffer: CVPixelBuffer?,
        mattePixelBuffer: CVPixelBuffer? = nil
    ) -> DepthPacketResult {

        let width = CVPixelBufferGetWidth(depthPixelBuffer)
        let height = CVPixelBufferGetHeight(depthPixelBuffer)

        // 1. Convert depth buffer (Float32 meters) -> [UInt16] millimeters.
        let depthMM = convertDepthBufferToMillimeters(depthPixelBuffer)

        // 2. Convert confidence buffer -> [UInt8].
        let confidence = convertConfidenceBufferToBytes(confidencePixelBuffer, width: width, height: height)

        // 3. Compress: RVL for depth, RLE for confidence.
        let rvlBytes = rvlEncode(depthMM)
        let confBytes = packConfidenceRLE(confidence)

        // 3b. Person-segmentation matte (v2): resample to the depth grid, normalize to a
        // 0/1 stencil, and RLE-compress with the same codec as confidence. Empty when absent.
        let matteBytes = mattePixelBuffer != nil
            ? packConfidenceRLE(convertMatteBufferToBytes(mattePixelBuffer, width: width, height: height))
            : []

        // 4. Build payload:
        // [UInt32 rvlLen BE][rvlBytes][UInt32 confLen BE][confBytes][UInt32 matteLen BE][matteBytes].
        let payload = buildPayload(rvlBytes: rvlBytes, confBytes: confBytes, matteBytes: matteBytes)

        // 5. Fragment into UDP datagrams with 20-byte headers.
        let packets = fragmentPayload(payload, frameSeq: frameSeq, timestampUs: timestampUs)

        return DepthPacketResult(
            packets: packets,
            rawDepthBytes: depthMM.count * MemoryLayout<UInt16>.size,
            compressedDepthBytes: rvlBytes.count
        )
    }

    /// Convert a flat array of depth values (meters, Float32) to millimeter UInt16 values.
    ///
    /// This is the core conversion logic, exposed as `public` for unit testing
    /// without requiring `kCVPixelFormatType_DepthFloat32` CVPixelBuffers
    /// (unavailable on the simulator).
    ///
    /// - Parameters:
    ///   - meters: Flat array of per-pixel depth values in meters.
    ///   - pixelCount: Expected number of pixels (array must have this many elements).
    /// - Returns: Array of millimeter values; `0` for invalid pixels.
    public static func depthMetersToMillimeters(_ meters: [Float32], pixelCount: Int) -> [UInt16] {
        assert(meters.count == pixelCount, "meters array length must equal pixelCount")
        return meters.map { value -> UInt16 in
            if value > 0, value.isFinite {
                return UInt16(clamping: Int(value * 1000))
            }
            return 0
        }
    }

    /// Real (not synthetic) depth + its RVL-compressed bytes, for building test
    /// vectors from an actual on-device capture (ticket A9 follow-up - see
    /// RVLTestVectorExporter). Exposed as `public` since `convertDepthBufferToMillimeters`
    /// below stays private - callers outside this file shouldn't need the raw
    /// millimeter-conversion step for anything except this specific use case.
    public static func captureDepthAndRVLBytes(depthPixelBuffer: CVPixelBuffer) -> (width: Int, height: Int, depthMM: [UInt16], rvlBytes: [UInt8]) {
        let width = CVPixelBufferGetWidth(depthPixelBuffer)
        let height = CVPixelBufferGetHeight(depthPixelBuffer)
        let depthMM = convertDepthBufferToMillimeters(depthPixelBuffer)
        let rvlBytes = rvlEncode(depthMM)
        return (width, height, depthMM, rvlBytes)
    }

    // MARK: - Depth conversion (CVPixelBuffer path)

    /// Convert a `kCVPixelFormatType_DepthFloat32` pixel buffer to a flat `[UInt16]`
    /// array of millimeter values. Non-positive or non-finite floats become `0` (invalid).
    private static func convertDepthBufferToMillimeters(_ buffer: CVPixelBuffer) -> [UInt16] {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let pixelCount = width * height

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return [UInt16](repeating: 0, count: pixelCount)
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var result = [UInt16](repeating: 0, count: pixelCount)

        for row in 0..<height {
            let rowPointer = baseAddress.advanced(by: row * bytesPerRow)
            let floats = rowPointer.bindMemory(to: Float32.self, capacity: width)

            for col in 0..<width {
                let value = floats[col]
                if value > 0, value.isFinite {
                    result[row * width + col] = UInt16(clamping: Int(value * 1000))
                }
                // else: stays 0 (invalid)
            }
        }

        return result
    }

    // MARK: - Confidence conversion

    /// Convert a `kCVPixelFormatType_OneComponent8` pixel buffer to a flat `[UInt8]` array.
    ///
    /// When `buffer` is `nil`, every pixel is set to `2` (high confidence).
    /// This signals to downstream consumers that the depth data should be treated as
    /// fully trustworthy — the convention for "depth available but no confidence map."
    private static func convertConfidenceBufferToBytes(_ buffer: CVPixelBuffer?, width: Int, height: Int) -> [UInt8] {
        guard let buffer else {
            // No confidence data — default to high confidence (2) for every pixel.
            return [UInt8](repeating: 2, count: width * height)
        }

        let pixelCount = width * height

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return [UInt8](repeating: 2, count: pixelCount)
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var result = [UInt8](repeating: 2, count: pixelCount)

        for row in 0..<height {
            let rowPointer = baseAddress.advanced(by: row * bytesPerRow)
            let bytes = rowPointer.bindMemory(to: UInt8.self, capacity: width)

            for col in 0..<width {
                result[row * width + col] = bytes[col]
            }
        }

        return result
    }

    // MARK: - Matte (person segmentation) conversion

    /// Convert a `kCVPixelFormatType_OneComponent8` person-segmentation matte pixel
    /// buffer to a flat `[UInt8]` array of `width × height` samples normalized to a
    /// 0/1 stencil (`0` = not-person, `1` = person).
    ///
    /// ARKit's segmentation buffer is NOT the depth resolution — it is larger and
    /// device-dependent — so each output sample is drawn from the nearest input pixel
    /// via integer scaling (nearest-neighbor downsample). ARKit encodes
    /// `ARSegmentationClass.person` as a nonzero raw value (255 or 1 depending on the
    /// device), so we normalize with "nonzero -> 1" for robustness.
    ///
    /// Returns `[]` when `buffer` is `nil`.
    private static func convertMatteBufferToBytes(_ buffer: CVPixelBuffer?, width: Int, height: Int) -> [UInt8] {
        guard let buffer else { return [] }

        let srcWidth = CVPixelBufferGetWidth(buffer)
        let srcHeight = CVPixelBufferGetHeight(buffer)
        let pixelCount = width * height

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard srcWidth > 0, srcHeight > 0, let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return [UInt8](repeating: 0, count: pixelCount)
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var result = [UInt8](repeating: 0, count: pixelCount)

        for row in 0..<height {
            // Map output row -> nearest input row via integer scaling.
            let srcRow = height > 0 ? (row * srcHeight) / height : 0
            let rowPointer = baseAddress.advanced(by: srcRow * bytesPerRow)
            let bytes = rowPointer.bindMemory(to: UInt8.self, capacity: srcWidth)

            for col in 0..<width {
                // Map output col -> nearest input col via integer scaling.
                let srcCol = width > 0 ? (col * srcWidth) / width : 0
                // Normalize: nonzero -> 1 (person), zero -> 0 (not-person).
                result[row * width + col] = bytes[srcCol] == 0 ? 0 : 1
            }
        }

        return result
    }

    // MARK: - Payload assembly

    /// Build the reassembled v2 payload:
    /// `[UInt32 rvlLen BE][rvlBytes][UInt32 confLen BE][confBytes][UInt32 matteLen BE][matteBytes]`.
    ///
    /// The matte section is ALWAYS present in v2: when `matteBytes` is empty, `matteLen == 0`
    /// is still written (4 bytes) with no trailing matte bytes.
    public static func buildPayload(rvlBytes: [UInt8], confBytes: [UInt8], matteBytes: [UInt8] = []) -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(4 + rvlBytes.count + 4 + confBytes.count + 4 + matteBytes.count)

        // RVL length (big-endian UInt32)
        let rvlLen = UInt32(rvlBytes.count).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: rvlLen) { Array($0) })
        payload.append(contentsOf: rvlBytes)

        // Confidence length (big-endian UInt32)
        let confLen = UInt32(confBytes.count).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: confLen) { Array($0) })
        payload.append(contentsOf: confBytes)

        // Matte length (big-endian UInt32) — always written, 0 when the matte is absent.
        let matteLen = UInt32(matteBytes.count).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: matteLen) { Array($0) })
        payload.append(contentsOf: matteBytes)

        return payload
    }

    /// Normalize a raw matte sample array to a 0/1 stencil (`0` -> `0`, any nonzero -> `1`).
    ///
    /// A pure helper exposed for unit testing the normalization convention without a
    /// `CVPixelBuffer` — the CVPixelBuffer path (`convertMatteBufferToBytes`) applies the
    /// same rule inline while resampling.
    public static func normalizeMatte(_ raw: [UInt8]) -> [UInt8] {
        raw.map { $0 == 0 ? 0 : 1 }
    }

    // MARK: - Fragmentation

    /// Split a payload into ≤1200-byte chunks, each preceded by a 20-byte fragment header.
    public static func fragmentPayload(_ payload: [UInt8], frameSeq: UInt32, timestampUs: UInt64) -> [Data] {
        let totalChunks = max(1, (payload.count + MaxPayloadPerFragment - 1) / MaxPayloadPerFragment)

        // Defensively clamp to UInt16.max — at 256x192 = 49152 pixels the raw depth
        // plane is ~98 KB; even uncompressed RVL won't come close to 65535 fragments.
        let fragCount: UInt16
        if totalChunks > Int(UInt16.max) {
            fragCount = UInt16.max
        } else {
            fragCount = UInt16(totalChunks)
        }

        var packets: [Data] = []
        packets.reserveCapacity(totalChunks)

        var offset = 0
        var fragIndex: UInt16 = 0

        while offset < payload.count {
            let end = min(offset + MaxPayloadPerFragment, payload.count)
            let chunk = Array(payload[offset..<end])

            let packet = buildFragmentHeader(
                frameSeq: frameSeq,
                timestampUs: timestampUs,
                fragIndex: fragIndex,
                fragCount: fragCount
            ) + chunk

            packets.append(Data(packet))

            offset = end
            fragIndex &+= 1
        }

        return packets
    }

    // MARK: - Fragment header

    /// Build the 20-byte fragment header (all fields big-endian):
    ///   magic(2) | version(1) | type(1) | frameSeq(4) | timestampUs(8) | fragIndex(2) | fragCount(2)
    public static func buildFragmentHeader(
        frameSeq: UInt32,
        timestampUs: UInt64,
        fragIndex: UInt16,
        fragCount: UInt16
    ) -> [UInt8] {
        var header: [UInt8] = []
        header.reserveCapacity(FragmentHeaderSize)

        let magic = DepthPacketMagic.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: magic) { Array($0) })

        header.append(DepthPacketVersion)
        header.append(DepthPacketType)

        let seq = frameSeq.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: seq) { Array($0) })

        let ts = timestampUs.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: ts) { Array($0) })

        let fIndex = fragIndex.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: fIndex) { Array($0) })

        let fCount = fragCount.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: fCount) { Array($0) })

        assert(header.count == FragmentHeaderSize, "Fragment header must be exactly 20 bytes")

        return header
    }
}
