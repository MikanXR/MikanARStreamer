import XCTest
import simd

final class PosePacketFramerTests: XCTestCase {

    // Wire protocol offsets (all big-endian):
    //   0-1:   magic (UInt16) = 0xAD01
    //   2:    version (UInt8) = 1
    //   3:    type (UInt8) = 2 (POSE)
    //   4-7:  frameSeq (UInt32)
    //   8-15: captureTimestampUs (UInt64)
    //   16-79:  transform[16] (Float32, row-major)
    //   80-83:  fx (Float32)
    //   84-87:  fy (Float32)
    //   88-91:  cx (Float32)
    //   92-95:  cy (Float32)
    //   96-99:  imageWidth (Float32)
    //   100-103: imageHeight (Float32)
    // Total: 104 bytes
    private static let packetSize = 104

    // MARK: - Packet size

    func testPacketSize_isExactly104Bytes() {
        let packet = buildPacket()
        XCTAssertEqual(packet.count, Self.packetSize,
                       "Pose packet must be exactly 104 bytes " +
                       "(header:16 + transform:64 + intrinsics:16 + resolution:8)")
    }

    // MARK: - Header fields

    func testHeader_magic() {
        let packet = buildPacket(frameSeq: 42)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE16(at: 0), 0xAD01, "magic")
    }

    func testHeader_version() {
        let packet = buildPacket()
        XCTAssertEqual(packet[2], 1, "version")
    }

    func testHeader_type() {
        let packet = buildPacket()
        XCTAssertEqual(packet[3], 2, "type")
    }

    func testHeader_frameSeq() {
        let packet = buildPacket(frameSeq: 0x01020304)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE32(at: 4), 0x01020304, "frameSeq")
    }

    func testHeader_frameSeqZero() {
        let packet = buildPacket(frameSeq: 0)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE32(at: 4), 0, "frameSeq zero")
    }

    func testHeader_frameSeqMaxUInt32() {
        let packet = buildPacket(frameSeq: UInt32.max)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE32(at: 4), UInt32.max, "frameSeq UInt32.max")
    }

    func testHeader_timestampUs() {
        let packet = buildPacket(timestampUs: 1_234_567_890)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE64(at: 8), 1_234_567_890, "timestampUs")
    }

    func testHeader_timestampUsZero() {
        let packet = buildPacket(timestampUs: 0)
        let bytes = [UInt8](packet)
        XCTAssertEqual(bytes.loadBE64(at: 8), 0, "timestampUs zero")
    }

    // MARK: - Transform (row-major on wire, offset 16..79)

    func testTransform_identityMatrix() {
        let identity = simd_float4x4(
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(0, 0, 0, 1))
        let packet = buildPacket(transform: identity)
        let bytes = [UInt8](packet)

        // Row 0: 1 0 0 0
        XCTAssertEqual(bytes.readBEFloat(at: 16), 1.0, "row0,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 20), 0.0, "row0,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 24), 0.0, "row0,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 28), 0.0, "row0,col3")
        // Row 1: 0 1 0 0
        XCTAssertEqual(bytes.readBEFloat(at: 32), 0.0, "row1,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 36), 1.0, "row1,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 40), 0.0, "row1,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 44), 0.0, "row1,col3")
        // Row 2: 0 0 1 0
        XCTAssertEqual(bytes.readBEFloat(at: 48), 0.0, "row2,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 52), 0.0, "row2,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 56), 1.0, "row2,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 60), 0.0, "row2,col3")
        // Row 3: 0 0 0 1
        XCTAssertEqual(bytes.readBEFloat(at: 64), 0.0, "row3,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 68), 0.0, "row3,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 72), 0.0, "row3,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 76), 1.0, "row3,col3")
    }

    func testTransform_customValues_writtenRowMajor() {
        // col0=(11,21,31,41), col1=(12,22,32,42), col2=(13,23,33,43), col3=(14,24,34,44)
        // Mathematical rows: row0=(11,12,13,14), row1=(21,22,23,24), etc.
        // Wire format is row-major.
        let transform = simd_float4x4(
            simd_float4(11, 21, 31, 41),
            simd_float4(12, 22, 32, 42),
            simd_float4(13, 23, 33, 43),
            simd_float4(14, 24, 34, 44)
        )
        let packet = buildPacket(transform: transform)
        let bytes = [UInt8](packet)

        for row in 0..<4 {
            for col in 0..<4 {
                let expected = Float32(10 * (row + 1) + (col + 1))
                let offset = 16 + row * 16 + col * 4
                XCTAssertEqual(bytes.readBEFloat(at: offset), expected,
                               "element [\(row)][\(col)] should be \(expected)")
            }
        }
    }

    func testTransform_columnMajorToRowMajor_encoding() {
        // col0=(1,2,3,4), col1=(5,6,7,8), col2=(9,10,11,12), col3=(13,14,15,16)
        // Mathematical rows: row0=(1,5,9,13), row1=(2,6,10,14), row2=(3,7,11,15), row3=(4,8,12,16)
        // Wire format is row-major — each mathematical row written sequentially, no transpose.
        let transform = simd_float4x4(
            simd_float4(1, 2, 3, 4),
            simd_float4(5, 6, 7, 8),
            simd_float4(9, 10, 11, 12),
            simd_float4(13, 14, 15, 16)
        )
        let packet = buildPacket(transform: transform)
        let bytes = [UInt8](packet)

        // Row 0 on wire: 1, 5, 9, 13
        XCTAssertEqual(bytes.readBEFloat(at: 16), 1, "row0,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 20), 5, "row0,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 24), 9, "row0,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 28), 13, "row0,col3")
        // Row 1 on wire: 2, 6, 10, 14
        XCTAssertEqual(bytes.readBEFloat(at: 32), 2, "row1,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 36), 6, "row1,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 40), 10, "row1,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 44), 14, "row1,col3")
        // Row 2 on wire: 3, 7, 11, 15
        XCTAssertEqual(bytes.readBEFloat(at: 48), 3, "row2,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 52), 7, "row2,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 56), 11, "row2,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 60), 15, "row2,col3")
        // Row 3 on wire: 4, 8, 12, 16
        XCTAssertEqual(bytes.readBEFloat(at: 64), 4, "row3,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 68), 8, "row3,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 72), 12, "row3,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 76), 16, "row3,col3")
    }

    func testTransform_withTranslation() {
        // ARKit-style transform: translation in 4th column.
        // col0=(1,0,0,0), col1=(0,1,0,0), col2=(0,0,1,0), col3=(100,200,300,1)
        // Mathematical matrix:
        //   1   0   0   100
        //   0   1   0   200
        //   0   0   1   300
        //   0   0   0   1
        // Wire format is row-major, so each row is written sequentially.
        let transform = simd_float4x4(
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(100, 200, 300, 1)
        )
        let packet = buildPacket(transform: transform)
        let bytes = [UInt8](packet)

        // Row 0 on wire: 1, 0, 0, 100
        XCTAssertEqual(bytes.readBEFloat(at: 16), 1, "row0,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 20), 0, "row0,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 24), 0, "row0,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 28), 100, "row0,col3 translation x")
        // Row 1 on wire: 0, 1, 0, 200
        XCTAssertEqual(bytes.readBEFloat(at: 32), 0, "row1,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 36), 1, "row1,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 40), 0, "row1,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 44), 200, "row1,col3 translation y")
        // Row 2 on wire: 0, 0, 1, 300
        XCTAssertEqual(bytes.readBEFloat(at: 48), 0, "row2,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 52), 0, "row2,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 56), 1, "row2,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 60), 300, "row2,col3 translation z")
        // Row 3 on wire: 0, 0, 0, 1
        XCTAssertEqual(bytes.readBEFloat(at: 64), 0, "row3,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 68), 0, "row3,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 72), 0, "row3,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 76), 1, "row3,col3 homogeneous")
    }

    func testTransform_negativeValues() {
        // col0=(-1,0,0,0), col1=(0,-1,0,0), col2=(0,0,-1,0), col3=(-50,25.5,0,1)
        // Mathematical matrix:
        //   -1   0    0   -50
        //    0  -1    0   25.5
        //    0   0   -1    0
        //    0   0    0    1
        // Wire format is row-major.
        let transform = simd_float4x4(
            simd_float4(-1, 0, 0, 0),
            simd_float4(0, -1, 0, 0),
            simd_float4(0, 0, -1, 0),
            simd_float4(-50, 25.5, 0, 1)
        )
        let packet = buildPacket(transform: transform)
        let bytes = [UInt8](packet)

        // Row 0 on wire: -1, 0, 0, -50
        XCTAssertEqual(bytes.readBEFloat(at: 16), -1, "row0,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 20), 0, "row0,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 24), 0, "row0,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 28), -50, "row0,col3 translation x")
        // Row 1 on wire: 0, -1, 0, 25.5
        XCTAssertEqual(bytes.readBEFloat(at: 32), 0, "row1,col0")
        XCTAssertEqual(bytes.readBEFloat(at: 36), -1, "row1,col1")
        XCTAssertEqual(bytes.readBEFloat(at: 40), 0, "row1,col2")
        XCTAssertEqual(bytes.readBEFloat(at: 44), 25.5, "row1,col3 translation y")
    }

    func testTransform_zeroMatrix() {
        let transform = simd_float4x4(
            simd_float4(0, 0, 0, 0),
            simd_float4(0, 0, 0, 0),
            simd_float4(0, 0, 0, 0),
            simd_float4(0, 0, 0, 0))
        let packet = buildPacket(transform: transform)
        let bytes = [UInt8](packet)

        for row in 0..<4 {
            for col in 0..<4 {
                let offset = 16 + row * 16 + col * 4
                XCTAssertEqual(bytes.readBEFloat(at: offset), 0.0,
                               "zero matrix [\(row)][\(col)]")
            }
        }
    }

    // MARK: - Intrinsics (offset 80..95)

    func testIntrinsics_extraction() {
        // [1200  0   640]     col0=(1200,0,0), col1=(0,900,0), col2=(640,360,1)
        // [   0 900  360]
        // [   0   0    1]
        let intrinsics = simd_float3x3(
            simd_float3(1200, 0, 0),
            simd_float3(0, 900, 0),
            simd_float3(640, 360, 1)
        )
        let packet = buildPacket(intrinsics: intrinsics)
        let bytes = [UInt8](packet)

        XCTAssertEqual(bytes.readBEFloat(at: 80), 1200, "fx")
        XCTAssertEqual(bytes.readBEFloat(at: 84), 900, "fy")
        XCTAssertEqual(bytes.readBEFloat(at: 88), 640, "cx")
        XCTAssertEqual(bytes.readBEFloat(at: 92), 360, "cy")
    }

    func testIntrinsics_zero() {
        let intrinsics = simd_float3x3(
            simd_float3(0, 0, 0),
            simd_float3(0, 0, 0),
            simd_float3(0, 0, 0))
        let packet = buildPacket(intrinsics: intrinsics)
        let bytes = [UInt8](packet)

        XCTAssertEqual(bytes.readBEFloat(at: 80), 0, "fx")
        XCTAssertEqual(bytes.readBEFloat(at: 84), 0, "fy")
        XCTAssertEqual(bytes.readBEFloat(at: 88), 0, "cx")
        XCTAssertEqual(bytes.readBEFloat(at: 92), 0, "cy")
    }

    // MARK: - Image resolution (offset 96..103)

    func testImageResolution_1920x1080() {
        let packet = buildPacket(imageResolution: CGSize(width: 1920, height: 1080))
        let bytes = [UInt8](packet)

        XCTAssertEqual(bytes.readBEFloat(at: 96), 1920, "width")
        XCTAssertEqual(bytes.readBEFloat(at: 100), 1080, "height")
    }

    func testImageResolution_640x480() {
        let packet = buildPacket(imageResolution: CGSize(width: 640, height: 480))
        let bytes = [UInt8](packet)

        XCTAssertEqual(bytes.readBEFloat(at: 96), 640, "width")
        XCTAssertEqual(bytes.readBEFloat(at: 100), 480, "height")
    }

    // MARK: - End-to-end

    func testEndToEnd_fullPacket() {
        let transform = simd_float4x4(
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(100, 200, 300, 1)
        )
        let intrinsics = simd_float3x3(
            simd_float3(500, 0, 0),
            simd_float3(0, 600, 0),
            simd_float3(320, 240, 1)
        )

        let packet = PosePacketFramer.buildPosePacket(
            frameSeq: 999,
            timestampUs: 12_345_678,
            transform: transform,
            intrinsics: intrinsics,
            imageResolution: CGSize(width: 640, height: 480)
        )

        let bytes = [UInt8](packet)
        XCTAssertEqual(packet.count, Self.packetSize)

        // Header
        XCTAssertEqual(bytes.loadBE16(at: 0), 0xAD01)
        XCTAssertEqual(bytes[2], 1)
        XCTAssertEqual(bytes[3], 2)
        XCTAssertEqual(bytes.loadBE32(at: 4), 999)
        XCTAssertEqual(bytes.loadBE64(at: 8), 12_345_678)

        // Transform is written row-major (camera-to-world, no transpose).
        // simd col3=(100,200,300,1) is the translation column, so the mathematical
        // matrix — and thus the row-major wire layout — is:
        //   1   0   0   100
        //   0   1   0   200
        //   0   0   1   300
        //   0   0   0   1
        // Row 0 on wire: 1, 0, 0, 100
        XCTAssertEqual(bytes.readBEFloat(at: 16), 1)
        XCTAssertEqual(bytes.readBEFloat(at: 20), 0)
        XCTAssertEqual(bytes.readBEFloat(at: 24), 0)
        XCTAssertEqual(bytes.readBEFloat(at: 28), 100)

        // Row 3 on wire: 0, 0, 0, 1
        XCTAssertEqual(bytes.readBEFloat(at: 64), 0)
        XCTAssertEqual(bytes.readBEFloat(at: 68), 0)
        XCTAssertEqual(bytes.readBEFloat(at: 72), 0)
        XCTAssertEqual(bytes.readBEFloat(at: 76), 1)

        // Intrinsics
        XCTAssertEqual(bytes.readBEFloat(at: 80), 500, "fx")
        XCTAssertEqual(bytes.readBEFloat(at: 84), 600, "fy")
        XCTAssertEqual(bytes.readBEFloat(at: 88), 320, "cx")
        XCTAssertEqual(bytes.readBEFloat(at: 92), 240, "cy")

        // Resolution
        XCTAssertEqual(bytes.readBEFloat(at: 96), 640, "width")
        XCTAssertEqual(bytes.readBEFloat(at: 100), 480, "height")
    }

    // MARK: - Big-endian float encoding

    func testFloatBigEndian_one() {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.writeBEFloat(1.0, at: 0)
        XCTAssertEqual(bytes, [0x3F, 0x80, 0x00, 0x00], "1.0 BE encoding")
    }

    func testFloatBigEndian_zero() {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.writeBEFloat(0.0, at: 0)
        XCTAssertEqual(bytes, [0x00, 0x00, 0x00, 0x00], "0.0 BE encoding")
    }

    func testFloatBigEndian_negativeOne() {
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.writeBEFloat(-1.0, at: 0)
        XCTAssertEqual(bytes, [0xBF, 0x80, 0x00, 0x00], "-1.0 BE encoding")
    }

    func testFloatBigEndian_roundTrip() {
        let values: [Float32] = [0, 1, -1, 12345.678, -999.999, .pi, .infinity, -.infinity]
        for value in values {
            var bytes = [UInt8](repeating: 0, count: 4)
            bytes.writeBEFloat(value, at: 0)
            let decoded = bytes.readBEFloat(at: 0)
            XCTAssertEqual(decoded, value, "round-trip for \(value)")
        }
    }

    // MARK: - Helpers

    /// Build a packet with customizable parameters (defaults to safe zero/identity values).
    private func buildPacket(
        frameSeq: UInt32 = 0,
        timestampUs: UInt64 = 0,
        transform: simd_float4x4 = simd_float4x4(
            simd_float4(1, 0, 0, 0),
            simd_float4(0, 1, 0, 0),
            simd_float4(0, 0, 1, 0),
            simd_float4(0, 0, 0, 1)),
        intrinsics: simd_float3x3 = simd_float3x3(
            simd_float3(0, 0, 0),
            simd_float3(0, 0, 0),
            simd_float3(0, 0, 0)),
        imageResolution: CGSize = .zero
    ) -> Data {
        PosePacketFramer.buildPosePacket(
            frameSeq: frameSeq,
            timestampUs: timestampUs,
            transform: transform,
            intrinsics: intrinsics,
            imageResolution: imageResolution
        )
    }
}

// MARK: - Byte reading helpers

private extension [UInt8] {
    func loadBE16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    func loadBE32(at offset: Int) -> UInt32 {
        UInt32(self[offset]) << 24 | UInt32(self[offset + 1]) << 16 |
        UInt32(self[offset + 2]) << 8 | UInt32(self[offset + 3])
    }

    func loadBE64(at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(self[offset + i]) }
        return v
    }

    func readBEFloat(at offset: Int) -> Float32 {
        var bits: UInt32 = 0
        bits |= UInt32(self[offset]) << 24
        bits |= UInt32(self[offset + 1]) << 16
        bits |= UInt32(self[offset + 2]) << 8
        bits |= UInt32(self[offset + 3])
        return Float32(bitPattern: bits)
    }

    mutating func writeBEFloat(_ value: Float32, at offset: Int) {
        let bytes = Swift.withUnsafeBytes(of: value.bitPattern.bigEndian) { Array($0) }
        self[offset] = bytes[0]
        self[offset + 1] = bytes[1]
        self[offset + 2] = bytes[2]
        self[offset + 3] = bytes[3]
    }
}
