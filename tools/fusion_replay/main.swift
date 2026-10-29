import Foundation
import simd

// Fuses a take's depth with the phone's FusionVolume, every third frame like
// the editor, and writes the mesh as binary little-endian PLY. Built for
// macOS from the app's own fusion sources by build.sh.
//
// usage: fusion_replay <extracted take dir> <out.ply> [tabletop|room]

// Stand-ins for the two app types the fusion sources reach, which live in
// files that also pull in ARKit
struct DepthFrame: Sendable {
    let width: Int
    let height: Int
    let depthMillimetres: [UInt16]
    let confidence: [UInt8]
}

func pinholeIntrinsics(_ k: simd_float3x3) -> (fx: Float, fy: Float, cx: Float, cy: Float) {
    (fx: k.columns.0.x, fy: k.columns.1.y, cx: k.columns.2.x, cy: k.columns.2.y)
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
var settings = CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "room" ? FusionSettings.room : .tabletop
settings.maxBlocks = 10_000_000

let pose = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("movie.pose.json"))) as! [String: Any]
let frames = pose["frames"] as! [[String: Any]]
let width = pose["depth_width"] as! Int
let height = pose["depth_height"] as! Int
let imageWidth = Float(pose["image_width"] as! Int)
let imageHeight = Float(pose["image_height"] as! Int)
let depthData = try Data(contentsOf: directory.appendingPathComponent("movie.depth.bin"))
let confidenceData = try Data(contentsOf: directory.appendingPathComponent("movie.conf.bin"))
let pixels = width * height

// The editor's keyframes are every third frame in time order
let order = frames.indices.sorted { (frames[$0]["time_us"] as! NSNumber).uint64Value < (frames[$1]["time_us"] as! NSNumber).uint64Value }

let volume = FusionVolume(settings: settings)
var integrateSeconds: [Double] = []
// The live cadence: the changed regions after every fifth integration
var copySeconds: [Double] = []
var extractSeconds: [Double] = []
for (n, i) in order.enumerated() where n % 3 == 0 {
    let frame = frames[i]
    let depth: [UInt16] = depthData.subdata(in: (i * pixels * 2)..<((i + 1) * pixels * 2)).withUnsafeBytes {
        Array($0.bindMemory(to: UInt16.self))
    }
    let confidence = [UInt8](confidenceData.subdata(in: (i * pixels)..<((i + 1) * pixels)))
    let t = (frame["transform"] as! [NSNumber]).map { $0.floatValue }
    // Row-major, rows outer
    let cameraToWorld = simd_float4x4(rows: [SIMD4<Float>(t[0], t[1], t[2], t[3]), SIMD4<Float>(t[4], t[5], t[6], t[7]),
                                             SIMD4<Float>(t[8], t[9], t[10], t[11]), SIMD4<Float>(t[12], t[13], t[14], t[15])])
    let sx = Float(width) / imageWidth
    let sy = Float(height) / imageHeight
    let observation = DepthObservation(
        depth: DepthFrame(width: width, height: height, depthMillimetres: depth, confidence: confidence),
        cameraToWorld: cameraToWorld,
        fx: (frame["fx"] as! NSNumber).floatValue * sx, fy: (frame["fy"] as! NSNumber).floatValue * sy,
        cx: (frame["cx"] as! NSNumber).floatValue * sx, cy: (frame["cy"] as! NSNumber).floatValue * sy)
    let start = Date()
    volume.integrate(observation)
    integrateSeconds.append(Date().timeIntervalSince(start))
    if integrateSeconds.count % 5 == 0 {
        let copyStart = Date()
        let extraction = FusionExtraction(changedIn: volume)
        copySeconds.append(Date().timeIntervalSince(copyStart))
        let extractStart = Date()
        _ = extraction?.meshes()
        extractSeconds.append(Date().timeIntervalSince(extractStart))
    }
}

let extractAllStart = Date()
let mesh = volume.extractMesh()
let extractAllSeconds = Date().timeIntervalSince(extractAllStart)
let sorted = integrateSeconds.sorted()
let sortedExtract = extractSeconds.sorted()
let sortedCopy = copySeconds.sorted()
print("frames \(frames.count), integrated \(volume.framesIntegrated) of \(integrateSeconds.count), blocks \(volume.blockCount) (\(volume.blockCount * FusionVolume.blockVoxels * 8 / 1_000_000) MB)")
print(String(format: "integrate ms p50 %.1f p90 %.1f max %.1f, extract all %.0f ms",
             sorted[sorted.count / 2] * 1000, sorted[sorted.count * 9 / 10] * 1000, sorted.last! * 1000, extractAllSeconds * 1000))
print(String(format: "live copies ms p50 %.1f p90 %.1f max %.1f",
             sortedCopy[sortedCopy.count / 2] * 1000, sortedCopy[sortedCopy.count * 9 / 10] * 1000,
             sortedCopy.last! * 1000))
print(String(format: "live extraction passes ms p50 %.1f p90 %.1f max %.1f",
             sortedExtract[sortedExtract.count / 2] * 1000, sortedExtract[sortedExtract.count * 9 / 10] * 1000,
             sortedExtract.last! * 1000))
print("mesh \(mesh.vertices.count) vertices, \(mesh.triangleCount) triangles")

var ply = Data("ply\nformat binary_little_endian 1.0\nelement vertex \(mesh.vertices.count)\nproperty float x\nproperty float y\nproperty float z\nproperty float nx\nproperty float ny\nproperty float nz\nelement face \(mesh.triangleCount)\nproperty list uchar uint vertex_indices\nend_header\n".utf8)
for (vertex, normal) in zip(mesh.vertices, mesh.normals) {
    for value in [vertex.x, vertex.y, vertex.z, normal.x, normal.y, normal.z] {
        withUnsafeBytes(of: value.bitPattern.littleEndian) { ply.append(contentsOf: $0) }
    }
}
for t in 0..<mesh.triangleCount {
    ply.append(3)
    for k in 0..<3 {
        withUnsafeBytes(of: mesh.indices[t * 3 + k].littleEndian) { ply.append(contentsOf: $0) }
    }
}
try ply.write(to: output)
print("wrote \(output.path)")
