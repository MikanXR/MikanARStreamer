import Foundation
import VideoToolbox

// MARK: - Wire protocol constants

private let MattePacketMagic: UInt16 = 0xAD01
private let MattePacketVersion: UInt8 = 1  // matte channel's own versioning (distinct from depth v2)
private let MattePacketType: UInt8 = 3     // MATTE
private let FragmentHeaderSize = 20         // bytes
private let MaxPayloadPerFragment = 1200    // bytes

/// Assembles the ARKit person-segmentation matte into wire-format UDP fragments for
/// the dedicated matte channel (`basePort+3`).
///
/// Unlike the previous approach (which nearest-downsampled the matte to the depth grid
/// and piggybacked it in the depth payload), this framer sends the matte at its NATIVE
/// pixel resolution on its own channel. Each returned `Data` element is one UDP datagram
/// consisting of a 20-byte fragment header followed by a chunk of the RLE payload.
///
/// The fragment header layout is byte-for-byte identical to the depth channel's, but the
/// matte channel carries its own version (`1`) and packet type (`3`).
public struct MattePacketFramer {

    // MARK: - Public API

    /// Build an array of UDP datagrams for a single matte frame.
    ///
    /// - Parameters:
    ///   - frameSeq: Monotonically increasing sequence number (shared with video/depth/pose).
    ///   - timestampUs: Capture timestamp in microseconds.
    ///   - mattePixelBuffer: Person-segmentation matte (`kCVPixelFormatType_OneComponent8`,
    ///     device-dependent native resolution). Sent at its native resolution — NOT resampled.
    ///     The stencil is normalized to a 0/1 byte array (nonzero -> 1) and RLE-compressed with
    ///     the same codec as the depth channel's confidence plane (`packConfidenceRLE`).
    /// - Returns: Array of `Data`, each ready to be sent as one UDP datagram.
    public static func buildMattePackets(
        frameSeq: UInt32,
        timestampUs: UInt64,
        mattePixelBuffer: CVPixelBuffer
    ) -> [Data] {

        // 1. Read the matte buffer at native resolution -> 0/1 stencil bytes (row-major).
        let (width, height, bytes) = convertMatteBufferToNormalizedBytes(mattePixelBuffer)

        // 2. RLE-compress the stencil with the same codec used for depth confidence.
        let rleBytes = packConfidenceRLE(bytes)

        // 3. Build payload: [UInt32 width BE][UInt32 height BE][UInt32 rleLen BE][rle bytes].
        let payload = buildMattePayload(width: width, height: height, rleBytes: rleBytes)

        // 4. Fragment into UDP datagrams with 20-byte headers.
        return fragmentPayload(payload, frameSeq: frameSeq, timestampUs: timestampUs)
    }

    // MARK: - Matte (person segmentation) conversion

    /// Read a `kCVPixelFormatType_OneComponent8` person-segmentation matte pixel buffer
    /// at its NATIVE resolution into a row-major `[UInt8]` stencil normalized to 0/1
    /// (`0` = not-person, any nonzero -> `1` = person).
    ///
    /// ARKit encodes `ARSegmentationClass.person` as a nonzero raw value (255 or 1 depending
    /// on the device), so we normalize with "nonzero -> 1" for robustness. The buffer's
    /// `bytesPerRow` may include padding beyond `width`, so each row is read via its stride.
    ///
    /// - Returns: The native `(width, height)` and a `width * height` byte array of 0/1 samples.
    private static func convertMatteBufferToNormalizedBytes(_ buffer: CVPixelBuffer) -> (width: Int, height: Int, bytes: [UInt8]) {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let pixelCount = width * height

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        guard width > 0, height > 0, let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return (width, height, [UInt8](repeating: 0, count: max(0, pixelCount)))
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var result = [UInt8](repeating: 0, count: pixelCount)

        for row in 0..<height {
            let rowPointer = baseAddress.advanced(by: row * bytesPerRow)
            let bytes = rowPointer.bindMemory(to: UInt8.self, capacity: width)

            for col in 0..<width {
                // Normalize: nonzero -> 1 (person), zero -> 0 (not-person).
                result[row * width + col] = bytes[col] == 0 ? 0 : 1
            }
        }

        return (width, height, result)
    }

    // MARK: - Payload assembly

    /// Build the reassembled matte payload:
    /// `[UInt32 width BE][UInt32 height BE][UInt32 rleLen BE][rleBytes]`.
    ///
    /// Exposed as `public` for unit testing without a `CVPixelBuffer`.
    public static func buildMattePayload(width: Int, height: Int, rleBytes: [UInt8]) -> [UInt8] {
        var payload: [UInt8] = []
        payload.reserveCapacity(4 + 4 + 4 + rleBytes.count)

        // Width (big-endian UInt32)
        let w = UInt32(width).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: w) { Array($0) })

        // Height (big-endian UInt32)
        let h = UInt32(height).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: h) { Array($0) })

        // RLE length (big-endian UInt32)
        let rleLen = UInt32(rleBytes.count).bigEndian
        payload.append(contentsOf: withUnsafeBytes(of: rleLen) { Array($0) })
        payload.append(contentsOf: rleBytes)

        return payload
    }

    /// Normalize a raw matte sample array to a 0/1 stencil (`0` -> `0`, any nonzero -> `1`).
    ///
    /// A pure helper exposed for unit testing the normalization convention without a
    /// `CVPixelBuffer` — the CVPixelBuffer path (`convertMatteBufferToNormalizedBytes`)
    /// applies the same rule inline while reading.
    public static func normalizeMatte(_ raw: [UInt8]) -> [UInt8] {
        raw.map { $0 == 0 ? 0 : 1 }
    }

    // MARK: - Fragmentation

    /// Split a payload into ≤1200-byte chunks, each preceded by a 20-byte fragment header.
    public static func fragmentPayload(_ payload: [UInt8], frameSeq: UInt32, timestampUs: UInt64) -> [Data] {
        let totalChunks = max(1, (payload.count + MaxPayloadPerFragment - 1) / MaxPayloadPerFragment)

        // Defensively clamp to UInt16.max. Even a large native matte (e.g. 1920x1440) RLE-
        // compresses far below 65535 fragments for a real person silhouette.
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
    ///   magic(2)=0xAD01 | version(1)=1 | type(1)=3 | frameSeq(4) | timestampUs(8) | fragIndex(2) | fragCount(2)
    public static func buildFragmentHeader(
        frameSeq: UInt32,
        timestampUs: UInt64,
        fragIndex: UInt16,
        fragCount: UInt16
    ) -> [UInt8] {
        var header: [UInt8] = []
        header.reserveCapacity(FragmentHeaderSize)

        let magic = MattePacketMagic.bigEndian
        header.append(contentsOf: withUnsafeBytes(of: magic) { Array($0) })

        header.append(MattePacketVersion)
        header.append(MattePacketType)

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
