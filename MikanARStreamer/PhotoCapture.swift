import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import simd

/// What a photo capture produced.
struct PhotoCaptureResult: Sendable {
    let imageURL: URL
    let poseTrackURL: URL
    let width: Int
    let height: Int
    let bytes: Int
    /// The camera's pose in ARKit world space when the frame was taken, which
    /// a flow's motion detector measures the later frames against.
    let transform: simd_float4x4
}

enum PhotoCaptureError: Error, LocalizedError {
    case jpegEncodingFailed

    var errorDescription: String? {
        switch self {
        case .jpegEncodingFailed: return "JPEG encoding produced no data"
        }
    }
}

/// Writes one captured frame as a JPEG with a one-frame pose track beside it.
///
/// Runs synchronously on the caller's thread. The caller hands it a frame off
/// the capture thread, since a JPEG encode is too slow to sit in ARKit's
/// delegate callback.
enum PhotoCapture {

    /// Shared because a CIContext caches compiled kernels and is expensive to
    /// create. The type is thread safe and the SDK marks it Sendable, so one
    /// instance can serve every caller.
    private static let context = CIContext()

    static func write(_ frame: CapturedFrame, to url: URL, sessionId: String) throws -> PhotoCaptureResult {
        let width = CVPixelBufferGetWidth(frame.colorPixelBuffer)
        let height = CVPixelBufferGetHeight(frame.colorPixelBuffer)

        // The image is written exactly as the sensor delivered it: no rotation
        // and no EXIF orientation tag. The pose track's intrinsics describe the
        // sensor's landscape image, and a viewer that honored an orientation tag
        // would present a picture those intrinsics no longer fit.
        let image = CIImage(cvPixelBuffer: frame.colorPixelBuffer)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = context.jpegRepresentation(
            of: image,
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [quality: 0.95]
        ) else {
            throw PhotoCaptureError.jpegEncodingFailed
        }
        try data.write(to: url, options: .atomic)

        let poseTrack = PoseTrackWriter(sessionId: sessionId, imageWidth: width, imageHeight: height)
        poseTrack.append(frame)
        let poseTrackURL = PoseTrack.sidecarURL(for: url)
        try poseTrack.write(to: poseTrackURL)

        return PhotoCaptureResult(
            imageURL: url,
            poseTrackURL: poseTrackURL,
            width: width,
            height: height,
            bytes: data.count,
            transform: frame.transform
        )
    }
}
