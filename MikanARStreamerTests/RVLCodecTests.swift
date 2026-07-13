import XCTest
@testable import MikanARStreamer

final class RVLCodecTests: XCTestCase {

    // MARK: - RVL round-trip

    func testRvlRoundTrip_allZeros() {
        let depth = [UInt16](repeating: 0, count: 49_152)  // 256×192
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "all-zero depth frame should round-trip exactly")
    }

    func testRvlRoundTrip_allMax() {
        let depth = [UInt16](repeating: UInt16.max, count: 49_152)
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "all-max depth frame should round-trip exactly")
    }

    func testRvlRoundTrip_empty() {
        let depth: [UInt16] = []
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 0)
        XCTAssertEqual(decoded, depth, "empty array should round-trip")
    }

    func testRvlRoundTrip_singleElement() {
        let depth: [UInt16] = [0]
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 1)
        XCTAssertEqual(decoded, depth)
    }

    func testRvlRoundTrip_singleNonZero() {
        let depth: [UInt16] = [5000]
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 1)
        XCTAssertEqual(decoded, depth)
    }

    func testRvlRoundTrip_alternating() {
        // Worst case: alternating zero/non-zero — no compression benefit
        var depth: [UInt16] = []
        for i in 0..<49_152 {
            depth.append(i % 2 == 0 ? 0 : UInt16(i))
        }
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "alternating zero/non-zero should round-trip")
    }

    func testRvlRoundTrip_monotonic() {
        // Monotonic increasing values — small deltas, good compression
        var depth: [UInt16] = []
        for i in 0..<49_152 {
            depth.append(UInt16(min(i, 65535)))
        }
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "monotonic depth should round-trip")
    }

    func testRvlRoundTrip_realisticDepth() {
        // Simulate a realistic depth map: clusters of valid depth with zero gaps
        var depth: [UInt16] = []
        depth.reserveCapacity(49_152)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<49_152 {
            if i % 100 < 20 {
                depth.append(0)  // 20% invalid pixels in blocks
            } else {
                // Realistic depth: 500–10000 micrometers with small variation
                let base = UInt16(500 + (i % 9500))
                let variation = UInt16(Int.random(in: 0..<50, using: &rng))
                depth.append(min(base + variation, UInt16.max))
            }
        }
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "realistic depth data should round-trip")
    }

    func testRvlRoundTrip_randomData() {
        var depth: [UInt16] = []
        depth.reserveCapacity(49_152)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<49_152 {
            depth.append(UInt16.random(in: 0...UInt16.max, using: &rng))
        }
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "random data should round-trip")
    }

    func testRvlRoundTrip_zeroRunsAndNonZeroRuns() {
        // Explicit pattern: zeros, values, zeros, values
        var depth: [UInt16] = []
        // 100 zeros
        depth.append(contentsOf: [UInt16](repeating: 0, count: 100))
        // 50 sequential values
        for i in 1...50 { depth.append(UInt16(i * 100)) }
        // 200 zeros
        depth.append(contentsOf: [UInt16](repeating: 0, count: 200))
        // 10 values
        for i in 1...10 { depth.append(UInt16(5000 + i)) }
        // Pad to 49152 with zeros
        while depth.count < 49_152 { depth.append(0) }

        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 49_152)
        XCTAssertEqual(decoded, depth, "mixed zero/non-zero runs should round-trip")
    }

    // MARK: - RVL compression ratio

    func testRvlCompression_allZeros() {
        let depth = [UInt16](repeating: 0, count: 49_152)
        let encoded = rvlEncode(depth)
        // All zeros should compress to a tiny amount (single zero-run)
        let ratio = Double(encoded.count) / Double(depth.count * MemoryLayout<UInt16>.size)
        XCTAssertLessThan(ratio, 0.01, "all-zero frame should compress to <1% of raw size, got \(ratio)")
    }

    func testRvlCompression_realisticDepth() {
        var depth: [UInt16] = []
        depth.reserveCapacity(49_152)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<49_152 {
            if i % 100 < 20 {
                depth.append(0)
            } else {
                let base = UInt16(500 + (i % 9500))
                let variation = UInt16(Int.random(in: 0..<50, using: &rng))
                depth.append(min(base + variation, UInt16.max))
            }
        }
        let encoded = rvlEncode(depth)
        let rawSize = depth.count * MemoryLayout<UInt16>.size
        let ratio = Double(encoded.count) / Double(rawSize)
        // Realistic depth data should compress well
        XCTAssertLessThan(ratio, 0.5, "realistic depth should compress to <50% of raw size, got \(ratio)")
    }

    // MARK: - Confidence RLE round-trip

    func testConfidenceRLE_roundTrip_allSame() {
        let confidence = [UInt8](repeating: 2, count: 49_152)
        let packed = packConfidenceRLE(confidence)
        let unpacked = unpackConfidenceRLE(packed)
        XCTAssertEqual(unpacked, confidence, "uniform confidence should round-trip")
    }

    func testConfidenceRLE_roundTrip_empty() {
        let confidence: [UInt8] = []
        let packed = packConfidenceRLE(confidence)
        let unpacked = unpackConfidenceRLE(packed)
        XCTAssertEqual(unpacked, confidence, "empty confidence should round-trip")
    }

    func testConfidenceRLE_roundTrip_alternating() {
        var confidence: [UInt8] = []
        for i in 0..<49_152 {
            confidence.append(UInt8(i % 3))  // cycle 0/1/2
        }
        let packed = packConfidenceRLE(confidence)
        let unpacked = unpackConfidenceRLE(packed)
        XCTAssertEqual(unpacked, confidence, "alternating confidence values should round-trip")
    }

    func testConfidenceRLE_roundTrip_realistic() {
        var confidence: [UInt8] = []
        confidence.reserveCapacity(49_152)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<49_152 {
            // Clustered: high confidence in the middle, low at edges
            if i % 100 < 20 {
                confidence.append(0)  // low confidence for invalid pixels
            } else {
                confidence.append(UInt8(Int.random(in: 1...2, using: &rng)))
            }
        }
        let packed = packConfidenceRLE(confidence)
        let unpacked = unpackConfidenceRLE(packed)
        XCTAssertEqual(unpacked, confidence, "realistic confidence should round-trip")
    }

    func testConfidenceRLE_longRun() {
        // Run longer than 255 — should split into multiple pairs
        let confidence = [UInt8](repeating: 1, count: 500)
        let packed = packConfidenceRLE(confidence)
        let unpacked = unpackConfidenceRLE(packed)
        XCTAssertEqual(unpacked, confidence, "runs >255 should split and still round-trip")
        // Should produce at least 3 pairs: [1,255], [1,245]
        XCTAssertGreaterThan(packed.count, 2, "long run should produce multiple byte pairs")
    }

    func testConfidenceRLE_compressionRatio() {
        let confidence = [UInt8](repeating: 2, count: 49_152)
        let packed = packConfidenceRLE(confidence)
        // 49152 / 255 = 192 remainder 252 -> 193 pairs -> 386 bytes
        XCTAssertEqual(packed.count, 386, "uniform confidence should compress to 193 byte-pairs (386 bytes)")
        // Still massive compression: 386 vs 49152
        XCTAssertLessThan(Double(packed.count) / Double(confidence.count), 0.01, "should compress to <1% of raw size")
    }

    // MARK: - Edge cases

    func testRvlEncode_decode_boundaryValues() {
        let depth: [UInt16] = [0, 1, 2, 1000, 65535, 0, 0]
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 7)
        XCTAssertEqual(decoded, depth, "boundary values should round-trip")
    }

    func testRvlEncode_decode_twoValueRun() {
        // Two consecutive non-zero values with a large delta
        let depth: [UInt16] = [100, 65435, 0]
        let encoded = rvlEncode(depth)
        let decoded = rvlDecode(encoded, expectedCount: 3)
        XCTAssertEqual(decoded, depth, "two-value run with large delta should round-trip")
    }
}
