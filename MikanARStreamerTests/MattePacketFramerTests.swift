import XCTest

final class MattePacketFramerTests: XCTestCase {

    // MARK: - Fragment header

    func testFragmentHeaderSize() {
        let header = MattePacketFramer.buildFragmentHeader(
            frameSeq: 42, timestampUs: 1_000_000, fragIndex: 0, fragCount: 1)
        XCTAssertEqual(header.count, 20)
    }

    func testFragmentHeaderFields_version1Type3() {
        let header = MattePacketFramer.buildFragmentHeader(
            frameSeq: 42, timestampUs: 1_000_000, fragIndex: 3, fragCount: 7)
        let p = parseHeader(header)
        XCTAssertEqual(p.magic, 0xAD01)
        XCTAssertEqual(p.version, 1)  // matte channel's own version, distinct from depth v2
        XCTAssertEqual(p.type, 3)     // MATTE
        XCTAssertEqual(p.frameSeq, 42)
        XCTAssertEqual(p.timestampUs, 1_000_000)
        XCTAssertEqual(p.fragIndex, 3)
        XCTAssertEqual(p.fragCount, 7)
    }

    // MARK: - Payload layout

    func testPayloadStructure_byteLayout() {
        let width = 1920
        let height = 1440
        let rleBytes: [UInt8] = [1, 5, 0, 7]  // e.g. RLE pairs (value, runLength)
        let payload = MattePacketFramer.buildMattePayload(width: width, height: height, rleBytes: rleBytes)
        // 4 (width) + 4 (height) + 4 (rleLen) + 4 (rle) = 16.
        XCTAssertEqual(payload.count, 16)

        let w = payload.loadBE(offset: 0) as UInt32
        XCTAssertEqual(w, 1920)
        let h = payload.loadBE(offset: 4) as UInt32
        XCTAssertEqual(h, 1440)
        let rleLen = payload.loadBE(offset: 8) as UInt32
        XCTAssertEqual(rleLen, 4)
        XCTAssertEqual(Array(payload[12...]), rleBytes)
    }

    func testPayloadStructure_emptyRLE() {
        let payload = MattePacketFramer.buildMattePayload(width: 256, height: 192, rleBytes: [])
        // 4 + 4 + 4 + 0 = 12.
        XCTAssertEqual(payload.count, 12)
        XCTAssertEqual(payload.loadBE(offset: 0) as UInt32, 256)
        XCTAssertEqual(payload.loadBE(offset: 4) as UInt32, 192)
        XCTAssertEqual(payload.loadBE(offset: 8) as UInt32, 0)
    }

    // MARK: - Normalization

    func testNormalizeMatte_mapsNonzeroToOne() {
        let raw: [UInt8] = [0, 1, 2, 255, 0, 128]
        let normalized = MattePacketFramer.normalizeMatte(raw)
        XCTAssertEqual(normalized, [0, 1, 1, 1, 0, 1])
    }

    // MARK: - Fragmentation

    func testFragmentation_singleFragment() {
        let payload = [UInt8](0..<100)
        let packets = MattePacketFramer.fragmentPayload(payload, frameSeq: 1, timestampUs: 1000)
        XCTAssertEqual(packets.count, 1)
        let h = parseHeader([UInt8](packets[0].prefix(20)))
        XCTAssertEqual(h.version, 1)
        XCTAssertEqual(h.type, 3)
        XCTAssertEqual(h.fragIndex, 0)
        XCTAssertEqual(h.fragCount, 1)
        XCTAssertEqual(h.frameSeq, 1)
        XCTAssertEqual(h.timestampUs, 1000)
        XCTAssertEqual(Array(packets[0][20...]), payload)
    }

    func testFragmentation_twoFragments() {
        var payload: [UInt8] = []
        for i in 0..<1201 { payload.append(UInt8(i % 256)) }
        let packets = MattePacketFramer.fragmentPayload(payload, frameSeq: 42, timestampUs: 5000)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].count, 1220)
        XCTAssertEqual(packets[1].count, 21)
        let h0 = parseHeader([UInt8](packets[0].prefix(20)))
        XCTAssertEqual(h0.fragIndex, 0)
        XCTAssertEqual(h0.fragCount, 2)
        let h1 = parseHeader([UInt8](packets[1].prefix(20)))
        XCTAssertEqual(h1.fragIndex, 1)
        XCTAssertEqual(h1.fragCount, 2)
        XCTAssertEqual(reassemble(packets), payload)
    }

    func testFragmentation_exactlyAtBoundary() {
        let payload = [UInt8](repeating: 0xAA, count: 1200)
        let packets = MattePacketFramer.fragmentPayload(payload, frameSeq: 1, timestampUs: 0)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].count, 1220)
    }

    // MARK: - End-to-end

    func testEndToEnd_payloadAndFragmentation() {
        // Synthetic native-resolution stencil: a rectangular "person" region -> nonzero.
        let width = 320
        let height = 240
        var raw = [UInt8](repeating: 0, count: width * height)
        for row in 60..<180 {
            for col in 100..<220 {
                raw[row * width + col] = 255
            }
        }
        let normalized = MattePacketFramer.normalizeMatte(raw)
        let rleBytes = packConfidenceRLE(normalized)
        let payload = MattePacketFramer.buildMattePayload(width: width, height: height, rleBytes: rleBytes)
        let packets = MattePacketFramer.fragmentPayload(payload, frameSeq: 99, timestampUs: 12_345_678)

        for (i, packet) in packets.enumerated() {
            XCTAssertLessThanOrEqual(packet.count, 1220)
            let h = parseHeader([UInt8](packet.prefix(20)))
            XCTAssertEqual(h.magic, 0xAD01)
            XCTAssertEqual(h.version, 1)
            XCTAssertEqual(h.type, 3)
            XCTAssertEqual(h.frameSeq, 99)
            XCTAssertEqual(h.timestampUs, 12_345_678)
            XCTAssertEqual(h.fragIndex, UInt16(i))
            XCTAssertEqual(h.fragCount, UInt16(packets.count))
        }

        let reassembled = reassemble(packets)
        let w = reassembled.loadBE(offset: 0) as UInt32
        let h = reassembled.loadBE(offset: 4) as UInt32
        let rleLen = reassembled.loadBE(offset: 8) as UInt32
        XCTAssertEqual(w, UInt32(width))
        XCTAssertEqual(h, UInt32(height))
        XCTAssertEqual(rleLen, UInt32(rleBytes.count))
        let decodedRLE = Array(reassembled[12..<(12 + Int(rleLen))])
        XCTAssertEqual(decodedRLE, rleBytes)
        // Round-trip the RLE back to the 0/1 stencil.
        let decodedStencil = unpackConfidenceRLE(decodedRLE)
        XCTAssertEqual(decodedStencil, normalized)
    }

    // MARK: - Helpers

    private struct FH { var magic: UInt16; var version: UInt8; var type: UInt8; var frameSeq: UInt32; var timestampUs: UInt64; var fragIndex: UInt16; var fragCount: UInt16 }

    private func parseHeader(_ bytes: [UInt8]) -> FH {
        var o = 0
        let magic = bytes.loadBE(offset: o) as UInt16; o += 2
        let version = bytes[o]; o += 1
        let type = bytes[o]; o += 1
        let frameSeq = bytes.loadBE(offset: o) as UInt32; o += 4
        let timestampUs = bytes.loadBE(offset: o) as UInt64; o += 8
        let fragIndex = bytes.loadBE(offset: o) as UInt16; o += 2
        let fragCount = bytes.loadBE(offset: o) as UInt16
        return FH(magic: magic, version: version, type: type, frameSeq: frameSeq, timestampUs: timestampUs, fragIndex: fragIndex, fragCount: fragCount)
    }

    private func reassemble(_ packets: [Data]) -> [UInt8] {
        var p: [UInt8] = []
        for packet in packets { p.append(contentsOf: [UInt8](packet[20...])) }
        return p
    }
}

private extension [UInt8] {
    func loadBE<T: FixedWidthInteger>(offset: Int) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size { v = (v << 8) | T(self[offset + i]) }
        return v
    }
}
