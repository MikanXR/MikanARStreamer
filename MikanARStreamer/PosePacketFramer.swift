
import Foundation
import simd

/// Wire-format pose packet framer.
///
/// Produces a single 104-byte UDP datagram (big-endian) per captured AR frame.
///
/// ## Row-major encoding
///
/// Swift's `simd_float4x4` stores its 16 floats in **column-major** order in memory
/// (column 0, then column 1, then column 2, then column 3).  The wire protocol
/// requires **row-major** order (row 0, then row 1, then row 2, then row 3).
///
/// We iterate row-by-row, using `m[row, col]` to access each mathematical element
/// and write it in row-major order.  The receiver reads row-major and obtains the
/// original camera-to-world matrix directly — no transpose needed.
public struct PosePacketFramer {

    /// Total wire size: 16 (header) + 64 (transform) + 16 (intrinsics) + 8 (resolution) = 104
    ///
    /// Note: the spec document states "12 + 64 + 16 + 8 = 100" but the header fields
    /// (magic:2 + version:1 + type:1 + frameSeq:4 + timestampUs:8) actually sum to 16.
    /// The receiver must match this 104-byte layout.
    private static let packetSize = 104
    private static let magic: UInt16 = 0xAD01
    private static let version: UInt8 = 1
    private static let type: UInt8 = 2

    /// Build a pose packet from an AR frame's capture data.
    ///
    /// - Parameters:
    ///   - frameSeq: Monotonically increasing sequence number correlating video/depth/pose streams.
    ///   - timestampUs: Capture timestamp in microseconds.
    ///   - transform: Camera-to-world 4×4 transform (ARKit `frame.camera.transform`).
    ///                Stored column-major in simd; written row-major on the wire.
    ///   - intrinsics: Camera intrinsics 3×3 matrix (ARKit `frame.camera.intrinsics`).
    ///                 Only fx, fy, cx, cy are serialized.
    ///   - imageResolution: Color capture resolution (ARKit `frame.camera.imageResolution`).
    /// - Returns: Exactly 104 bytes, ready to send as a single UDP datagram.
    public static func buildPosePacket(
        frameSeq: UInt32,
        timestampUs: UInt64,
        transform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize
    ) -> Data {
        var buffer = [UInt8](repeating: 0, count: packetSize)
        var offset = 0

        // --- Header (16 bytes) ---
        writeBE(&buffer, magic, at: &offset)
        buffer[offset] = version; offset += 1
        buffer[offset] = type; offset += 1
        writeBE(&buffer, frameSeq, at: &offset)
        writeBE(&buffer, timestampUs, at: &offset)

        // --- Transform (64 bytes): 16 floats, row-major on the wire ---
        //
        // simd_float4x4 is column-major in memory.  We iterate row-by-row, accessing
        // each mathematical element via m[row, col] so the receiver reads the original
        // camera-to-world matrix directly.
        for row in 0..<4 {
            for col in 0..<4 {
                let value: Float32 = elementRowCol(row, col, transform)
                writeBE(&buffer, value, at: &offset)
            }
        }

        // --- Intrinsics (16 bytes): fx, fy, cx, cy ---
        // intrinsics matrix layout:  [fx  0  cx]
        //                            [0   fy cy]
        //                            [0   0  1 ]
        // Column-major storage: columns.0=(fx,0,0), columns.1=(0,fy,0), columns.2=(cx,cy,1)
        writeBE(&buffer, intrinsics.columns.0.x, at: &offset) // fx = [0][0]
        writeBE(&buffer, intrinsics.columns.1.y, at: &offset) // fy = [1][1]
        writeBE(&buffer, intrinsics.columns.2.x, at: &offset) // cx = [2][0]
        writeBE(&buffer, intrinsics.columns.2.y, at: &offset) // cy = [2][1]

        // --- Image resolution (8 bytes): width, height as floats ---
        writeBE(&buffer, Float32(imageResolution.width), at: &offset)
        writeBE(&buffer, Float32(imageResolution.height), at: &offset)

        assert(offset == packetSize, "Pose packet size mismatch: wrote \(offset) bytes, expected \(packetSize)")
        return Data(buffer)
    }

    // MARK: - Element access

    /// Access element at mathematical position [row, col] from simd_float4x4.
    ///
    /// simd_float4x4's subscript `m[a, b]` returns `columns[a][b]` — i.e. the
    /// element at **row b, column a**.  To get the mathematical element at [row, col]
    /// we must call `m[col, row]`.
    private static func elementRowCol(_ row: Int, _ col: Int, _ m: simd_float4x4) -> Float32 {
        return m[col, row]
    }

    // MARK: - Big-endian writers

    /// Write a UInt16 in big-endian byte order.
    /// Uses `withUnsafeBytes(of: .bigEndian)` — on little-endian hosts this correctly
    /// produces the big-endian byte sequence because the .bigEndian property swaps the
    /// bytes and withUnsafeBytes then reads them in host (LE) order, yielding BE bytes.
    private static func writeBE(_ buffer: inout [UInt8], _ value: UInt16, at offset: inout Int) {
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        buffer[offset] = bytes[0]
        buffer[offset + 1] = bytes[1]
        offset += 2
    }

    /// Write a UInt32 in big-endian byte order.
    private static func writeBE(_ buffer: inout [UInt8], _ value: UInt32, at offset: inout Int) {
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        buffer[offset] = bytes[0]
        buffer[offset + 1] = bytes[1]
        buffer[offset + 2] = bytes[2]
        buffer[offset + 3] = bytes[3]
        offset += 4
    }

    /// Write a UInt64 in big-endian byte order.
    private static func writeBE(_ buffer: inout [UInt8], _ value: UInt64, at offset: inout Int) {
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        for i in 0..<8 {
            buffer[offset + i] = bytes[i]
        }
        offset += 8
    }

    /// Write a Float32 in big-endian byte order.
    /// Floats have no native endianness — we re-interpret the bit pattern as a UInt32,
    /// swap to big-endian, then extract bytes via withUnsafeBytes (same approach as above).
    private static func writeBE(_ buffer: inout [UInt8], _ value: Float32, at offset: inout Int) {
        let bytes = withUnsafeBytes(of: value.bitPattern.bigEndian) { Array($0) }
        buffer[offset] = bytes[0]
        buffer[offset + 1] = bytes[1]
        buffer[offset + 2] = bytes[2]
        buffer[offset + 3] = bytes[3]
        offset += 4
    }
}
