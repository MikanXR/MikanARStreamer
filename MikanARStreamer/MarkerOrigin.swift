import ARKit
import Foundation
import simd

/// Marker-based tracking origin: the phone's half of it.
///
/// ARKit picks an arbitrary world origin each session, so a pose streamed to the
/// editor means something different on every run. Anchoring to a printed marker
/// fixes that, because the marker is a fixed physical point.
///
/// Detection deliberately lives in MikanXR rather than here. The editor already
/// detects ArUco markers with OpenCV, and every RTP packet this app sends already
/// carries the frame's camera-to-world pose and its intrinsics, so the editor has
/// everything it needs to solve for the marker and hand back where it sits. That
/// keeps one ArUco implementation rather than two, which matters because the
/// editor's dictionary is configurable and a second copy could silently drift out
/// of sync with it.
///
/// ARKit's own image tracking was tried first and does not work for this.
/// `ARReferenceImage.validate` accepts a rendered marker, but detection then
/// never fires against a real printed sheet, even one filling much of the frame
/// in good light that OpenCV reads instantly from the same capture. ARKit image
/// tracking is built to match detailed photographs, and marker art is repetitive
/// and nearly featureless by design.
enum MarkerOrigin {

    static func registerDebugCommands(session: StreamingSession) {
        // The editor computes marker-to-world for a frame it has detected in, and
        // sends it here as 16 row-major floats. Row-major matches how the pose
        // already travels in the RTP header extension, so both directions read
        // the same way.
        DebugChannel.shared.registerCommand("setmarkerorigin") { [weak session] argument in
            guard let session else { return ["error session released"] }
            guard let transform = parseRowMajorMatrix(argument) else {
                return ["usage: setmarkerorigin <16 row-major floats>"]
            }
            return session.setMarkerOrigin(markerToWorld: transform)
        }

        DebugChannel.shared.registerCommand("clearmarkerorigin") { [weak session] _ in
            guard let session else { return ["error session released"] }
            session.clearMarkerOrigin()
            return ["cleared"]
        }

        DebugChannel.shared.registerCommand("markerorigin") { [weak session] _ in
            guard let session else { return ["error session released"] }
            return session.markerOriginLines()
        }
    }

    /// Parse 16 whitespace-separated floats as a row-major 4x4.
    ///
    /// `simd_float4x4`'s initializer takes columns, so the rows read off the wire
    /// are transposed into it here rather than at the call site.
    static func parseRowMajorMatrix(_ text: String) -> simd_float4x4? {
        let values = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Float($0) }
        guard values.count == 16 else { return nil }

        var matrix = matrix_identity_float4x4
        for row in 0..<4 {
            for column in 0..<4 {
                matrix[column][row] = values[row * 4 + column]
            }
        }
        return matrix
    }

    /// Format a 4x4 as row-major lines, the same convention `setmarkerorigin`
    /// accepts, so a reported origin can be fed straight back in.
    static func rowMajorLines(_ matrix: simd_float4x4) -> [String] {
        (0..<4).map { row in
            let values = (0..<4).map { String(format: "%.6f", matrix[$0][row]) }
            return "m\(row) \(values.joined(separator: " "))"
        }
    }
}
