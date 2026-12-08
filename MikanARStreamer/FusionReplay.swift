import Foundation
import os
import simd

/// Fuses a recorded Track Camera capture on the device at the live cadence,
/// to measure what a take costs the phone without walking it again: every
/// third frame in time order (the editor's keyframes), with the changed
/// regions copied and extracted after every fifth integration, as a 30 fps
/// take integrates at 10 Hz and extracts at 2 Hz. The copy is the fusion
/// queue's share of a pass, and the extraction the extraction queue's. Runs on its own queue, one
/// replay at a time, and reports through `lines`.
final class FusionReplay: @unchecked Sendable {
    static let shared = FusionReplay()

    private let queue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.FusionReplay", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: [String]())

    /// The running replay's progress, or the last one's result
    var lines: [String] {
        state.withLock { $0 }
    }

    /// Start a replay of `archiveURL`, false when one is already running
    func start(archiveURL: URL, settings: FusionSettings) -> Bool {
        let started = state.withLock { lines -> Bool in
            if lines.first == "running" { return false }
            lines = ["running", "capture \(archiveURL.lastPathComponent)"]
            return true
        }
        guard started else { return false }
        queue.async { [self] in
            let result: [String]
            do {
                result = try Self.run(archiveURL: archiveURL, settings: settings) { progress in
                    self.state.withLock { $0 = ["running", "capture \(archiveURL.lastPathComponent)", progress] }
                }
            } catch {
                result = ["failed \(error.localizedDescription)"]
            }
            state.withLock { $0 = ["done", "capture \(archiveURL.lastPathComponent)"] + result }
        }
        return true
    }

    static func run(archiveURL: URL, settings: FusionSettings,
                    progress: (String) -> Void) throws -> [String] {
        let start = CFAbsoluteTimeGetCurrent()
        let archive = try CaptureArchiveReader(url: archiveURL)
        let manifest = try archive.readManifest()
        guard let poseMember = archive.member(for: .moviePose, in: manifest),
              let depthMember = archive.member(for: .depth, in: manifest),
              let confidenceMember = archive.member(for: .confidence, in: manifest) else {
            return ["failed the capture has no pose track or depth members"]
        }
        let track = try JSONDecoder().decode(PoseTrack.self, from: archive.readMember(poseMember))
        guard let width = track.depthWidth, let height = track.depthHeight else {
            return ["failed the pose track declares no depth"]
        }
        let pixels = width * height
        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }

        let volume = FusionVolume(settings: settings)
        let order = track.frames.indices.sorted { track.frames[$0].timeUs < track.frames[$1].timeUs }
        var integrateMs: [Double] = []
        var copyMs: [Double] = []
        var extractMs: [Double] = []
        var regionTriangles: [FusionBlockKey: Int] = [:]
        for (n, i) in order.enumerated() where n % 3 == 0 {
            try handle.seek(toOffset: depthMember.dataOffset + UInt64(i * pixels * 2))
            let depthBytes = try handle.read(upToCount: pixels * 2) ?? Data()
            try handle.seek(toOffset: confidenceMember.dataOffset + UInt64(i * pixels))
            let confidenceBytes = try handle.read(upToCount: pixels) ?? Data()
            guard depthBytes.count == pixels * 2, confidenceBytes.count == pixels else { break }
            let depth: [UInt16] = depthBytes.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }

            let frame = track.frames[i]
            let t = frame.transform
            let cameraToWorld = simd_float4x4(rows: [SIMD4<Float>(t[0], t[1], t[2], t[3]),
                                                     SIMD4<Float>(t[4], t[5], t[6], t[7]),
                                                     SIMD4<Float>(t[8], t[9], t[10], t[11]),
                                                     SIMD4<Float>(t[12], t[13], t[14], t[15])])
            let sx = Float(width) / Float(track.imageWidth)
            let sy = Float(height) / Float(track.imageHeight)
            let observation = DepthObservation(
                depth: DepthFrame(width: width, height: height, depthMillimetres: depth,
                                  confidence: [UInt8](confidenceBytes)),
                cameraToWorld: cameraToWorld,
                fx: frame.fx * sx, fy: frame.fy * sy, cx: frame.cx * sx, cy: frame.cy * sy)

            let integrateStart = CFAbsoluteTimeGetCurrent()
            volume.integrate(observation)
            integrateMs.append((CFAbsoluteTimeGetCurrent() - integrateStart) * 1000)
            if integrateMs.count % 5 == 0 {
                // The fusion queue's share, then the extraction queue's
                let copyStart = CFAbsoluteTimeGetCurrent()
                let extraction = FusionExtraction(changedIn: volume)
                copyMs.append((CFAbsoluteTimeGetCurrent() - copyStart) * 1000)
                let extractStart = CFAbsoluteTimeGetCurrent()
                for region in extraction?.meshes() ?? [] {
                    regionTriangles[region.region] = region.triangleCount > 0 ? region.triangleCount : nil
                }
                extractMs.append((CFAbsoluteTimeGetCurrent() - extractStart) * 1000)
            }
            if integrateMs.count % 50 == 0 {
                progress("frames \(integrateMs.count) of \(order.count / 3 + 1)")
            }
        }

        func quantiles(_ values: [Double]) -> String {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return "-" }
            return String(format: "p50 %.1f p90 %.1f max %.1f", sorted[sorted.count / 2],
                          sorted[sorted.count * 9 / 10], sorted.last!)
        }
        return [
            "frames \(integrateMs.count), integrated \(volume.framesIntegrated)",
            "blocks \(volume.blockCount), \(volume.blockCount * FusionVolume.blockVoxels * 8 / 1_000_000) MB",
            "integrateMs \(quantiles(integrateMs))",
            "copyMs \(quantiles(copyMs))",
            "extractMs \(quantiles(extractMs))",
            "regions \(regionTriangles.count), triangles \(regionTriangles.values.reduce(0, +))",
            String(format: "elapsed %.1f s", CFAbsoluteTimeGetCurrent() - start)
        ]
    }
}
