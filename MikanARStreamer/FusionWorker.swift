import Foundation
import os
import simd

/// The counters `fusion status` reports, readable from any thread
struct FusionStats: Sendable {
    var active = false
    var framesIntegrated = 0
    var dropped = 0
    var blocks = 0
    var regions = 0
    var triangles = 0
    var lastIntegrateMs: Double = 0
    /// The fusion queue's share of the last extraction pass, copying its blocks
    var lastCopyMs: Double = 0
    var lastExtractMs: Double = 0
}

/// One region's mesh, packed for SceneKit: positions and normals as three
/// packed floats per vertex, indices as 32-bit triangles. A region with no
/// triangles is one whose drawn mesh goes away.
struct FusionRegionMesh: Sendable {
    let region: FusionBlockKey
    let positions: Data
    let normals: Data
    let indices: Data
    let vertexCount: Int
    let triangleCount: Int

    init(region: FusionBlockKey, mesh: FusionMesh) {
        self.region = region
        vertexCount = mesh.vertices.count
        triangleCount = mesh.triangleCount
        positions = Self.packed(mesh.vertices)
        normals = Self.packed(mesh.normals)
        indices = mesh.indices.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// SIMD3<Float> strides 16 bytes, SceneKit reads 12
    private static func packed(_ vectors: [SIMD3<Float>]) -> Data {
        var floats: [Float] = []
        floats.reserveCapacity(vectors.count * 3)
        for vector in vectors {
            floats.append(vector.x)
            floats.append(vector.y)
            floats.append(vector.z)
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Fuses a take's depth on its own queue and hands the changed parts of the
/// mesh to the display. Observations arrive on ARKit's thread and are dropped
/// while the last is still being integrated, so the volume only ever works on
/// the newest frame and never holds up the recorder. The mesh is extracted
/// region by region: a region is `regionSide` blocks along each axis, and
/// only the regions holding a block that changed or was evicted are
/// extracted again. At most every `extractInterval`, and only once the last
/// pass has finished, the fusion queue copies those regions' blocks and a
/// second queue extracts them from the copy, so integration never waits on
/// extraction. Blocks that change meanwhile wait for the next pass.
final class FusionWorker: @unchecked Sendable {
    static let regionSide: Int32 = 4
    static let extractInterval: CFAbsoluteTime = 0.5

    private let queue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.Fusion", qos: .utility)
    private let extractQueue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.FusionExtract", qos: .utility)

    private struct Shared {
        var busy = false
        var extracting = false
        var stats = FusionStats()
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())

    // Fusion queue only
    private var volume = FusionVolume()
    private var lastExtractTime: CFAbsoluteTime = 0
    // Extraction queue only
    private var regionTriangles: [FusionBlockKey: Int] = [:]

    /// Called on the extraction queue with the regions whose mesh changed,
    /// and with `reset` when everything drawn before goes away first. Set
    /// once, before the first observation.
    var onRegions: (@Sendable (_ regions: [FusionRegionMesh], _ reset: Bool) -> Void)?

    var stats: FusionStats {
        shared.withLock { $0.stats }
    }

    func submit(_ observation: DepthObservation) {
        let accepted = shared.withLock { state -> Bool in
            guard state.stats.active else { return false }
            if state.busy {
                state.stats.dropped += 1
                return false
            }
            state.busy = true
            return true
        }
        guard accepted else { return }

        queue.async { [self] in
            let start = CFAbsoluteTimeGetCurrent()
            volume.integrate(observation)
            let integrateMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

            var copyMs: Double?
            let startExtraction = start - lastExtractTime >= Self.extractInterval
                && shared.withLock { state -> Bool in
                    if state.extracting { return false }
                    state.extracting = true
                    return true
                }
            if startExtraction {
                lastExtractTime = start
                let copyStart = CFAbsoluteTimeGetCurrent()
                let extraction = FusionExtraction(changedIn: volume)
                copyMs = (CFAbsoluteTimeGetCurrent() - copyStart) * 1000
                extractQueue.async { [self] in
                    extract(extraction)
                }
            }

            let frames = volume.framesIntegrated
            let blocks = volume.blockCount
            let measuredCopyMs = copyMs
            shared.withLock { state in
                state.busy = false
                state.stats.framesIntegrated = frames
                state.stats.blocks = blocks
                state.stats.lastIntegrateMs = integrateMs
                if let measuredCopyMs {
                    state.stats.lastCopyMs = measuredCopyMs
                }
            }
        }
    }

    /// On the extraction queue
    private func extract(_ extraction: FusionExtraction?) {
        let start = CFAbsoluteTimeGetCurrent()
        let regions = extraction?.meshes() ?? []
        let extractMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        for region in regions {
            regionTriangles[region.region] = region.triangleCount > 0 ? region.triangleCount : nil
        }
        let regionCount = regionTriangles.count
        let triangles = regionTriangles.values.reduce(0, +)
        shared.withLock { state in
            state.extracting = false
            state.stats.regions = regionCount
            state.stats.triangles = triangles
            if extraction != nil {
                state.stats.lastExtractMs = extractMs
            }
        }
        if !regions.isEmpty {
            onRegions?(regions, false)
        }
    }

    /// Start or stop taking observations with a preset. Either empties the volume.
    func configure(active: Bool, settings: FusionSettings) {
        shared.withLock { state in
            let extracting = state.extracting
            state.stats = FusionStats()
            state.stats.active = active
            state.extracting = extracting
        }
        queue.async { [self] in
            volume = FusionVolume(settings: settings)
            emptied()
        }
    }

    /// Empty the volume, keeping its preset
    func reset() {
        queue.async { [self] in
            volume.reset()
            emptied()
            shared.withLock { state in
                let active = state.stats.active
                let extracting = state.extracting
                state.stats = FusionStats()
                state.stats.active = active
                state.extracting = extracting
            }
        }
    }

    /// On the fusion queue. The display is cleared through the extraction
    /// queue, behind any pass already there, so a pass of the old volume
    /// cannot draw after the clear.
    private func emptied() {
        lastExtractTime = 0
        extractQueue.async { [self] in
            regionTriangles.removeAll()
            onRegions?([], true)
        }
    }

    // MARK: Regions

    static func region(of block: FusionBlockKey) -> FusionBlockKey {
        func floorDivide(_ value: Int32) -> Int32 {
            value >= 0 ? value / regionSide : -((-value + regionSide - 1) / regionSide)
        }
        return FusionBlockKey(floorDivide(block.x), floorDivide(block.y), floorDivide(block.z))
    }

    /// The mesh of every region holding a block that changed or was evicted
    /// since the last call, extracted at once. The worker splits the same
    /// work across its two queues.
    static func changedRegionMeshes(of volume: FusionVolume) -> [FusionRegionMesh] {
        FusionExtraction(changedIn: volume)?.meshes() ?? []
    }
}

/// One extraction pass: the regions holding a block that changed or was
/// evicted, and a copy of the blocks their extraction reads, taken from the
/// volume so the pass can run while the volume goes on integrating
struct FusionExtraction: @unchecked Sendable {
    let regions: [FusionBlockKey]
    let blocksByRegion: [FusionBlockKey: Set<FusionBlockKey>]
    /// Read only once made, by every region at once
    let volume: FusionVolume

    /// Takes the volume's changed blocks, nil when none changed
    init?(changedIn source: FusionVolume) {
        let changed = source.takeChangedBlocks()
        guard !changed.isEmpty else { return nil }
        let regions = Set(changed.map(FusionWorker.region(of:)))
        var blocksByRegion: [FusionBlockKey: Set<FusionBlockKey>] = [:]
        for key in source.blockKeys {
            let region = FusionWorker.region(of: key)
            if regions.contains(region) {
                blocksByRegion[region, default: []].insert(key)
            }
        }
        self.regions = Array(regions)
        self.blocksByRegion = blocksByRegion
        volume = source.copy(of: blocksByRegion.values.reduce(into: Set<FusionBlockKey>()) { $0.formUnion($1) })
    }

    /// Each region extracted whole from its blocks, the regions in parallel. A
    /// region whose blocks are all gone comes back with no triangles.
    func meshes() -> [FusionRegionMesh] {
        let regions = regions
        let blocksByRegion = blocksByRegion
        var meshes = [FusionRegionMesh?](repeating: nil, count: regions.count)
        meshes.withUnsafeMutableBufferPointer { meshBuffer in
            // Each region writes only its own slot
            nonisolated(unsafe) let out = meshBuffer
            nonisolated(unsafe) let sharedVolume = volume
            DispatchQueue.concurrentPerform(iterations: regions.count) { r in
                let region = regions[r]
                out[r] = FusionRegionMesh(region: region,
                                          mesh: sharedVolume.extractMesh(blocks: blocksByRegion[region] ?? []))
            }
        }
        return meshes.compactMap { $0 }
    }
}
