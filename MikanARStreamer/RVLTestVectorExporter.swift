import CoreVideo
import Foundation

/// Captures real on-device depth frames as RVL cross-check test vectors (ticket
/// A9's original goal, skipped at the time in favor of a synthetic/transliterated
/// oracle - see `arkit_rvl_swift_crosscheck_unit_tests.cpp` on the Mikan side for
/// that stopgap and its own note that it "is not a substitute for eventually
/// running both encoders against identical inputs on real hardware").
///
/// Not part of the live streaming pipeline - purely a manually-triggered dev/debug
/// tool (see the "Debug" section in `SettingsView`, shown only while a session is
/// active with depth streaming enabled).
///
/// Vectors are appended to `rvl_test_vectors.json` in the app's Documents
/// directory, which `Info.plist`'s `UIFileSharingEnabled`/
/// `LSSupportsOpeningDocumentsInPlace` make visible in the iOS Files app (On My
/// iPhone/iPad > Mikan AR Streamer) for export to a Mac. From there, copy the file
/// to `docs/rvl_test_vectors.json` in both this repo and MikanXR, where
/// `RVLCrossCheckTests.swift` and `arkit_rvl_real_capture_unit_tests.cpp`
/// respectively load and assert against it.
public enum RVLTestVectorExporter {
    /// One captured vector, matching the schema documented in `docs/README.md`.
    struct Vector: Codable {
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

    private static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rvl_test_vectors.json")
    }

    /// Path shown in the UI so the user knows where to find the file in the Files app.
    public static var exportedFilePath: String { fileURL.path }

    /// RVL-encodes `depthPixelBuffer` and appends it as a new vector to
    /// `rvl_test_vectors.json`, creating the file if it doesn't exist yet. Loads +
    /// rewrites the whole file each call - fine for a tool that runs a handful of
    /// times per debugging session, not a hot path.
    public static func capture(description: String, depthPixelBuffer: CVPixelBuffer) throws {
        let captured = DepthPacketFramer.captureDepthAndRVLBytes(depthPixelBuffer: depthPixelBuffer)
        let hex = captured.rvlBytes.map { String(format: "%02x", $0) }.joined()
        let vector = Vector(description: description, width: captured.width, height: captured.height,
                             input: captured.depthMM, expectedCompressedHex: hex)

        var vectors: [Vector] = []
        if let existing = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([Vector].self, from: existing) {
            vectors = decoded
        }
        vectors.append(vector)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(vectors)
        try data.write(to: fileURL, options: .atomic)
    }
}
