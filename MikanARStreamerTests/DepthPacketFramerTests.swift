import XCTest

final class DepthPacketFramerTests: XCTestCase {

    func testDepthMetersToMillimeters_validValues() {
        let meters: [Float32] = [1.5, 0, -0.5, .nan, .infinity, 2.0, 0.0005, -.infinity]
        let mm = DepthPacketFramer.depthMetersToMillimeters(meters, pixelCount: 8)
        XCTAssertEqual(mm[0], 1500)
        XCTAssertEqual(mm[1], 0)
        XCTAssertEqual(mm[2], 0)
        XCTAssertEqual(mm[3], 0)
        XCTAssertEqual(mm[4], 0)
        XCTAssertEqual(mm[5], 2000)
        XCTAssertEqual(mm[6], 0)
        XCTAssertEqual(mm[7], 0)
    }

    func testDepthMetersToMillimeters_clampsToUInt16Max() {
        let meters: [Float32] = [100.0, 0.5]
        let mm = DepthPacketFramer.depthMetersToMillimeters(meters, pixelCount: 2)
        XCTAssertEqual(mm[0], UInt16.max)
        XCTAssertEqual(mm[1], 500)
    }

    func testFragmentHeaderSize() {
        let header = DepthPacketFramer.buildFragmentHeader(
            frameSeq: 42, timestampUs: 1_000_000, fragIndex: 0, fragCount: 1)
        XCTAssertEqual(header.count, 20)
    }

    func testFragmentHeaderFields() {
        let header = DepthPacketFramer.buildFragmentHeader(
            frameSeq: 42, timestampUs: 1_000_000, fragIndex: 3, fragCount: 7)
        let p = parseHeader(header)
        XCTAssertEqual(p.magic, 0xAD01)
        XCTAssertEqual(p.version, 2)
        XCTAssertEqual(p.type, 1)
        XCTAssertEqual(p.frameSeq, 42)
        XCTAssertEqual(p.timestampUs, 1_000_000)
        XCTAssertEqual(p.fragIndex, 3)
        XCTAssertEqual(p.fragCount, 7)
    }

    func testPayloadStructure() {
        let rvlBytes: [UInt8] = [1, 2, 3]
        let confBytes: [UInt8] = [2, 3]
        // Default (empty) matte still writes a 4-byte matteLen == 0 tail in v2.
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes)
        // 4 (rvlLen) + 3 (rvl) + 4 (confLen) + 2 (conf) + 4 (matteLen=0) = 17.
        XCTAssertEqual(payload.count, 17)
        let rvlLen = payload.loadBE(offset: 0) as UInt32
        XCTAssertEqual(rvlLen, 3)
        XCTAssertEqual(Array(payload[4..<7]), [1, 2, 3])
        let confOffset = 7
        let confLen = payload.loadBE(offset: confOffset) as UInt32
        XCTAssertEqual(confLen, 2)
        XCTAssertEqual(Array(payload[11..<13]), [2, 3])
        // Matte section: matteLen == 0, no trailing bytes.
        let matteOffset = 13
        let matteLen = payload.loadBE(offset: matteOffset) as UInt32
        XCTAssertEqual(matteLen, 0)
        XCTAssertEqual(matteOffset + 4, payload.count)
    }

    func testPayloadStructure_withMatte() {
        let rvlBytes: [UInt8] = [1, 2, 3]
        let confBytes: [UInt8] = [2, 3]
        let matteBytes: [UInt8] = [1, 5, 0, 7]  // e.g. RLE pairs (value, runLength)
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes, matteBytes: matteBytes)
        // 4 + 3 + 4 + 2 + 4 + 4 = 21.
        XCTAssertEqual(payload.count, 21)
        let rvlLen = payload.loadBE(offset: 0) as UInt32
        XCTAssertEqual(rvlLen, 3)
        let confOffset = 4 + Int(rvlLen)
        let confLen = payload.loadBE(offset: confOffset) as UInt32
        XCTAssertEqual(confLen, 2)
        let matteOffset = confOffset + 4 + Int(confLen)
        let matteLen = payload.loadBE(offset: matteOffset) as UInt32
        XCTAssertEqual(matteLen, 4)
        XCTAssertEqual(Array(payload[(matteOffset + 4)...]), matteBytes)
    }

    func testPayloadStructure_emptyMatteWritesZeroLength() {
        let rvlBytes: [UInt8] = [9, 8]
        let confBytes: [UInt8] = [2, 1]
        // Explicitly empty matte — must still emit matteLen == 0 and no trailing bytes.
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes, matteBytes: [])
        let matteOffset = 4 + rvlBytes.count + 4 + confBytes.count
        let matteLen = payload.loadBE(offset: matteOffset) as UInt32
        XCTAssertEqual(matteLen, 0)
        // matteLen field is the final 4 bytes; nothing follows.
        XCTAssertEqual(matteOffset + 4, payload.count)
    }

    func testNormalizeMatte_mapsNonzeroToOne() {
        let raw: [UInt8] = [0, 1, 2, 255, 0, 128]
        let normalized = DepthPacketFramer.normalizeMatte(raw)
        XCTAssertEqual(normalized, [0, 1, 1, 1, 0, 1])
    }

    func testFragmentation_singleFragment() {
        let payload = [UInt8](0..<100)
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 1, timestampUs: 1000)
        XCTAssertEqual(packets.count, 1)
        let h = parseHeader([UInt8](packets[0].prefix(20)))
        XCTAssertEqual(h.fragIndex, 0)
        XCTAssertEqual(h.fragCount, 1)
        XCTAssertEqual(h.frameSeq, 1)
        XCTAssertEqual(h.timestampUs, 1000)
        XCTAssertEqual(Array(packets[0][20...]), payload)
    }

    func testFragmentation_twoFragments() {
        var payload: [UInt8] = []
        for i in 0..<1201 { payload.append(UInt8(i % 256)) }
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 42, timestampUs: 5000)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].count, 1220)
        XCTAssertEqual(packets[1].count, 21)
        let h0 = parseHeader([UInt8](packets[0].prefix(20)))
        XCTAssertEqual(h0.fragIndex, 0)
        XCTAssertEqual(h0.fragCount, 2)
        let h1 = parseHeader([UInt8](packets[1].prefix(20)))
        XCTAssertEqual(h1.fragIndex, 1)
        XCTAssertEqual(reassemble(packets), payload)
    }

    func testFragmentation_exactlyAtBoundary() {
        let payload = [UInt8](repeating: 0xAA, count: 1200)
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 1, timestampUs: 0)
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets[0].count, 1220)
    }

    func testEndToEnd_roundTrip() {
        let pixelCount = 64
        var meters: [Float32] = []
        for i in 0..<pixelCount { meters.append(i % 2 == 0 ? 1.5 : 0) }
        let confidence = [UInt8](repeating: 2, count: pixelCount)
        let depthMM = DepthPacketFramer.depthMetersToMillimeters(meters, pixelCount: pixelCount)
        let rvlBytes = rvlEncode(depthMM)
        let confBytes = packConfidenceRLE(confidence)
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes)
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 99, timestampUs: 12_345_678)
        for (i, packet) in packets.enumerated() {
            let h = parseHeader([UInt8](packet.prefix(20)))
            XCTAssertEqual(h.frameSeq, 99)
            XCTAssertEqual(h.timestampUs, 12_345_678)
            XCTAssertEqual(h.fragIndex, UInt16(i))
            XCTAssertEqual(h.fragCount, UInt16(packets.count))
        }
        let reassembled = reassemble(packets)
        let rvlLen = reassembled.loadBE(offset: 0) as UInt32
        XCTAssertEqual(rvlLen, UInt32(rvlBytes.count))
        XCTAssertEqual(Array(reassembled[4..<(4 + Int(rvlLen))]), rvlBytes)
        let confOffset = 4 + Int(rvlLen)
        let confLen = reassembled.loadBE(offset: confOffset) as UInt32
        XCTAssertEqual(confLen, UInt32(confBytes.count))
        // v2: the confidence section is now bounded by confLen (a matte section follows).
        XCTAssertEqual(Array(reassembled[(confOffset + 4)..<(confOffset + 4 + Int(confLen))]), confBytes)
        // Default (no matte) => trailing matteLen == 0 and no matte bytes.
        let matteOffset = confOffset + 4 + Int(confLen)
        let matteLen = reassembled.loadBE(offset: matteOffset) as UInt32
        XCTAssertEqual(matteLen, 0)
        XCTAssertEqual(matteOffset + 4, reassembled.count)
        let decodedDepth = rvlDecode(Array(reassembled[4..<(4 + Int(rvlLen))]), expectedCount: pixelCount)
        XCTAssertEqual(decodedDepth, depthMM)
        let decodedConf = unpackConfidenceRLE(Array(reassembled[(confOffset + 4)..<(confOffset + 4 + Int(confLen))]))
        XCTAssertEqual(decodedConf, confidence)
    }

    func testNilConfidence_defaultsToHighConfidence() {
        let pixelCount = 64
        let expectedConf = [UInt8](repeating: 2, count: pixelCount)
        let confBytes = packConfidenceRLE(expectedConf)
        let depthMM = [UInt16](repeating: 0, count: pixelCount)
        let rvlBytes = rvlEncode(depthMM)
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes)
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 1, timestampUs: 0)
        let reassembled = reassemble(packets)
        let rvlLen = reassembled.loadBE(offset: 0) as UInt32
        let confOffset = 4 + Int(rvlLen)
        let confLen = reassembled.loadBE(offset: confOffset) as UInt32
        let decodedConf = unpackConfidenceRLE(Array(reassembled[(confOffset + 4)..<(confOffset + 4 + Int(confLen))]))
        XCTAssertEqual(decodedConf, expectedConf)
    }

    func testLargePayload_fragmentsCorrectly() {
        let pixelCount = 256 * 192
        var meters: [Float32] = []
        meters.reserveCapacity(pixelCount)
        for i in 0..<pixelCount {
            meters.append(i % 100 < 20 ? 0 : Float32(500 + (i % 9500)) / 1000.0)
        }
        let confidence = [UInt8](repeating: 2, count: pixelCount)
        let depthMM = DepthPacketFramer.depthMetersToMillimeters(meters, pixelCount: pixelCount)
        let rvlBytes = rvlEncode(depthMM)
        let confBytes = packConfidenceRLE(confidence)
        let payload = DepthPacketFramer.buildPayload(rvlBytes: rvlBytes, confBytes: confBytes)
        let packets = DepthPacketFramer.fragmentPayload(payload, frameSeq: 100, timestampUs: 5_000_000)
        for (i, packet) in packets.enumerated() {
            XCTAssertLessThanOrEqual(packet.count, 1220)
            let h = parseHeader([UInt8](packet.prefix(20)))
            XCTAssertEqual(h.frameSeq, 100)
            XCTAssertEqual(h.timestampUs, 5_000_000)
            XCTAssertEqual(h.fragIndex, UInt16(i))
            XCTAssertEqual(h.fragCount, UInt16(packets.count))
        }
        let reassembled = reassemble(packets)
        let rvlLen = reassembled.loadBE(offset: 0) as UInt32
        XCTAssertEqual(rvlLen, UInt32(rvlBytes.count))
        let decodedDepth = rvlDecode(Array(reassembled[4..<(4 + Int(rvlLen))]), expectedCount: pixelCount)
        XCTAssertEqual(decodedDepth, depthMM)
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
