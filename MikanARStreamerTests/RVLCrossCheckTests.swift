import XCTest

/// Cross-checks the real on-device RVL encoder (`RVLCodec.swift`) against real
/// captured depth data from `docs/rvl_test_vectors.json` (ticket A9's original
/// goal). Complements `RVLCodecTests.swift`'s synthetic round-trip coverage and
/// `arkit_rvl_swift_crosscheck_unit_tests.cpp`'s hand-transliterated-oracle
/// coverage on the Mikan side, neither of which exercises a real device capture.
///
/// See `docs/README.md` for the fixture schema and how to add more vectors via
/// the app's "Debug: RVL Test Vector Capture" section (`SettingsView`).
final class RVLCrossCheckTests: XCTestCase {
    private struct Vector: Decodable {
        let description: String
        let width: Int
        let height: Int
        let input: [UInt16]
        let expectedCompressedHex: String

        enum CodingKeys: String, CodingKey {
            case description, width, height, input
            case expectedCompressedHex = "expected_compressed_hex"
        }
    }

    private func loadVectors() -> [Vector] {
        // docs/ sits at the repo root, one level up from this test file's own
        // MikanARStreamerTests/ directory.
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let fixtureURL = repoRoot.appendingPathComponent("docs/rvl_test_vectors.json")

        guard let data = try? Data(contentsOf: fixtureURL),
              let vectors = try? JSONDecoder().decode([Vector].self, from: data) else {
            return []
        }
        return vectors
    }

    private func hexToBytes(_ hex: String) -> [UInt8]? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// Empty (not-yet-populated) fixture is expected until real vectors are
    /// captured - skip rather than fail so this test doesn't block CI/other work
    /// before the device-capture step has happened.
    func testRealCapturedVectorsRoundTrip() throws {
        let vectors = loadVectors()
        guard !vectors.isEmpty else {
            throw XCTSkip("docs/rvl_test_vectors.json is empty - capture real vectors via the app's "
                          + "Settings screen (Debug: RVL Test Vector Capture) first, see docs/README.md")
        }

        for vector in vectors {
            XCTAssertEqual(vector.input.count, vector.width * vector.height,
                            "\(vector.description): input length doesn't match width*height")

            let encoded = rvlEncode(vector.input)
            let encodedHex = encoded.map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(encodedHex, vector.expectedCompressedHex,
                            "\(vector.description): rvlEncode(input) no longer matches the captured reference bytes")

            guard let expectedBytes = hexToBytes(vector.expectedCompressedHex) else {
                XCTFail("\(vector.description): expected_compressed_hex isn't valid hex")
                continue
            }
            let decoded = rvlDecode(expectedBytes, expectedCount: vector.input.count)
            XCTAssertEqual(decoded, vector.input, "\(vector.description): round-trip mismatch")
        }
    }
}
