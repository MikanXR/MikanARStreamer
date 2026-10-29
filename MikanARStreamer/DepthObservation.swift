import Foundation
import simd

/// One frame's depth as the live passes take it: the depth and confidence,
/// the camera's pose in ARKit world, and the pinhole intrinsics in depth pixels.
struct DepthObservation: Sendable {
    let depth: DepthFrame
    /// Camera to ARKit world, in ARKit's camera axes (+X right, +Y up, looking
    /// down -Z), as `ARCamera.transform` gives it
    let cameraToWorld: simd_float4x4
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float

    init(depth: DepthFrame, cameraToWorld: simd_float4x4, fx: Float, fy: Float, cx: Float, cy: Float) {
        self.depth = depth
        self.cameraToWorld = cameraToWorld
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
    }

    /// From the colour camera's intrinsics and image size, scaled to the depth
    /// map by `depth_width / image_width` and `depth_height / image_height`,
    /// the same scaling the editor applies to a take's depth records
    init(depth: DepthFrame, cameraToWorld: simd_float4x4, colorIntrinsics: simd_float3x3,
         imageWidth: Float, imageHeight: Float) {
        let pinhole = pinholeIntrinsics(colorIntrinsics)
        let scaleX = imageWidth > 0 ? Float(depth.width) / imageWidth : 0
        let scaleY = imageHeight > 0 ? Float(depth.height) / imageHeight : 0
        self.init(depth: depth, cameraToWorld: cameraToWorld,
                  fx: pinhole.fx * scaleX, fy: pinhole.fy * scaleY,
                  cx: pinhole.cx * scaleX, cy: pinhole.cy * scaleY)
    }

    /// Whether the depth and confidence cover the image and the intrinsics have a focal length
    var isValid: Bool {
        let pixelCount = depth.width * depth.height
        return depth.width > 2 && depth.height > 2
            && depth.depthMillimetres.count == pixelCount && depth.confidence.count == pixelCount
            && fx > 0 && fy > 0
    }

    var cameraPosition: SIMD3<Float> { Self.position(of: cameraToWorld) }

    /// The depth in metres, and which pixels the editor's fusion would use:
    /// kept by the flying pixel cull, confidence at least 1 (a nonzero
    /// fusion weight), and inside the depth range
    func usableDepth(depthMin: Float, depthMax: Float, gradientCull: Float) -> (metres: [Float], usable: [Bool]) {
        let metres = depth.depthMillimetres.map { Float($0) * 0.001 }
        var usable = Self.cullFlyingPixels(metres: metres, width: depth.width, height: depth.height,
                                           threshold: gradientCull)
        for i in usable.indices where usable[i] {
            let measured = metres[i]
            usable[i] = depth.confidence[i] >= 1 && measured >= depthMin && measured <= depthMax
        }
        return (metres, usable)
    }

    /// The editor fusion's per-pixel weight for ARKit's confidence: 0 low,
    /// 0.5 medium, 1 high
    static func fusionWeight(confidence: UInt8) -> Float {
        switch confidence {
        case 0: return 0
        case 1: return 0.5
        default: return 1
        }
    }

    /// The editor fusion's flying pixel cull: a valid pixel whose depth jumps
    /// by more than `threshold` of the nearer depth against a valid
    /// 4-neighbour is dropped along with that neighbour. Pairs are judged
    /// against the unmodified validity, so a dropped pixel still drops its
    /// other bad neighbours.
    static func cullFlyingPixels(metres: [Float], width: Int, height: Int, threshold: Float) -> [Bool] {
        let valid = metres.map { $0.isFinite && $0 > 0 }
        var keep = valid
        func relativeJump(_ a: Float, _ b: Float) -> Float {
            abs(a - b) / max(min(a, b), 1e-6)
        }
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                guard valid[i] else { continue }
                if x + 1 < width, valid[i + 1], relativeJump(metres[i + 1], metres[i]) > threshold {
                    keep[i] = false
                    keep[i + 1] = false
                }
                if y + 1 < height, valid[i + width], relativeJump(metres[i + width], metres[i]) > threshold {
                    keep[i] = false
                    keep[i + width] = false
                }
            }
        }
        return keep
    }

    // MARK: Axes

    /// The one conversion between the pixel grid's OpenCV camera axes and
    /// ARKit's camera axes: Y and Z flip
    static func arkitAxes(_ opencv: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(opencv.x, -opencv.y, -opencv.z)
    }

    static func position(of transform: simd_float4x4) -> SIMD3<Float> {
        SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
    }

    static func rotation(of transform: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(SIMD3<Float>(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
                      SIMD3<Float>(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
                      SIMD3<Float>(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
    }
}
