import Foundation
import simd

// MARK: - Settings

/// The fusion's knobs, the editor's `TsdfVolumeConfig` for the same preset
struct FusionSettings: Sendable, Equatable {
    /// Metres
    var voxelSize: Float
    /// Metres, the signed distance band around a surface
    var truncation: Float
    var depthMin: Float = 0.1
    var depthMax: Float = 5
    /// Relative depth jump to a 4-neighbour that drops a pixel
    var gradientCull: Float = 0.08
    /// Allocated blocks. Past it the farthest from the camera go first.
    var maxBlocks = 25_000

    /// The editor's tabletop preset
    static let tabletop = FusionSettings(voxelSize: 0.008, truncation: 0.032)
    /// The editor's room preset
    static let room = FusionSettings(voxelSize: 0.015, truncation: 0.06)
}

/// A block's integer coordinates: voxel `index` lies in block `floor(index / 8)`
struct FusionBlockKey: Hashable, Sendable {
    var x: Int32
    var y: Int32
    var z: Int32

    init(_ x: Int32, _ y: Int32, _ z: Int32) {
        self.x = x
        self.y = y
        self.z = z
    }

    init(voxel: SIMD3<Int32>) {
        let side = Int32(FusionVolume.blockSide)
        // Floor division, so negative voxels land in negative blocks
        x = voxel.x >= 0 ? voxel.x / side : -((-voxel.x + side - 1) / side)
        y = voxel.y >= 0 ? voxel.y / side : -((-voxel.y + side - 1) / side)
        z = voxel.z >= 0 ? voxel.z / side : -((-voxel.z + side - 1) / side)
    }

    var firstVoxel: SIMD3<Int32> { SIMD3<Int32>(x, y, z) &* Int32(FusionVolume.blockSide) }
}

/// A triangle mesh in ARKit world, wound counter-clockwise about the outward normal
struct FusionMesh: Sendable {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [UInt32] = []

    var triangleCount: Int { indices.count / 3 }
}

// MARK: - Volume

/// The editor's truncated signed distance fusion (`TsdfVolume`), sparse: the
/// volume is held only in blocks of 8 x 8 x 8 voxels allocated near the
/// surfaces the frames see, keyed in a hash, so it needs no bounds before the
/// take ends. Inside the allocated blocks every voxel follows the editor's
/// rule exactly: each frame's every voxel in view projects to its rounded
/// pixel, and where that pixel's usable depth lies no more than a truncation
/// in front of it, `min(sdf / truncation, 1)` folds into the voxel's running
/// average at the pixel's weight. Free space in front of a surface is written
/// as +1 like any other voxel, which is what erases a speck one frame put in
/// empty space. Voxel `index` is centred on `(index + 0.5) * voxelSize`.
///
/// Not thread safe: one owner feeds it from one queue.
final class FusionVolume {
    static let blockSide = 8
    static let blockVoxels = blockSide * blockSide * blockSide

    let settings: FusionSettings
    private(set) var blockKeys: [FusionBlockKey] = []
    private var blockIndex: [FusionBlockKey: Int] = [:]
    /// Per voxel, block after block: the signed distance over the truncation,
    /// 1 until observed, and the summed weight, 0 until observed
    private var tsdf: [Float] = []
    private var weights: [Float] = []
    /// Blocks a frame changed or eviction dropped since `takeChangedBlocks`
    private var changed: Set<FusionBlockKey> = []
    private(set) var framesIntegrated = 0

    init(settings: FusionSettings = .tabletop) {
        self.settings = settings
    }

    var blockCount: Int { blockKeys.count }

    func reset() {
        blockKeys.removeAll()
        blockIndex.removeAll()
        tsdf.removeAll()
        weights.removeAll()
        changed.removeAll()
        framesIntegrated = 0
    }

    /// The voxel holding a world point
    func voxelIndex(of point: SIMD3<Float>) -> SIMD3<Int32> {
        let cell = (point / settings.voxelSize).rounded(.down)
        return SIMD3<Int32>(Int32(cell.x), Int32(cell.y), Int32(cell.z))
    }

    func voxelCenter(_ index: SIMD3<Int32>) -> SIMD3<Float> {
        (SIMD3<Float>(Float(index.x), Float(index.y), Float(index.z)) + 0.5) * settings.voxelSize
    }

    /// A voxel's signed distance over the truncation and its weight, nil when
    /// its block is not allocated
    func voxel(_ index: SIMD3<Int32>) -> (tsdf: Float, weight: Float)? {
        let key = FusionBlockKey(voxel: index)
        guard let block = blockIndex[key] else { return nil }
        let i = block * Self.blockVoxels + Self.localIndex(index &- key.firstVoxel)
        return (tsdf[i], weights[i])
    }

    /// The blocks whose extracted surface may have changed since the last
    /// call: every block a frame changed or eviction dropped, and the blocks
    /// behind it on each axis, whose cubes read its first voxel layer. A
    /// dropped block is no longer in the volume, and extracts nothing.
    func takeChangedBlocks() -> Set<FusionBlockKey> {
        var result = changed
        for key in changed {
            for offset in [SIMD3<Int32>(-1, 0, 0), SIMD3<Int32>(0, -1, 0), SIMD3<Int32>(0, 0, -1),
                           SIMD3<Int32>(-1, -1, 0), SIMD3<Int32>(-1, 0, -1), SIMD3<Int32>(0, -1, -1),
                           SIMD3<Int32>(-1, -1, -1)] {
                let neighbour = FusionBlockKey(key.x + offset.x, key.y + offset.y, key.z + offset.z)
                if blockIndex[neighbour] != nil {
                    result.insert(neighbour)
                }
            }
        }
        changed.removeAll()
        return result
    }

    /// A volume holding copies of the given blocks and of the blocks after
    /// each of them on the axes, whose first voxel layer their extraction
    /// reads, so the copy extracts the given blocks exactly as this volume
    /// would while this volume goes on integrating
    func copy(of keys: Set<FusionBlockKey>) -> FusionVolume {
        var wanted = keys
        for key in keys {
            for n in 1..<8 {
                wanted.insert(FusionBlockKey(key.x + Int32(n & 1), key.y + Int32((n >> 1) & 1),
                                             key.z + Int32((n >> 2) & 1)))
            }
        }
        let copy = FusionVolume(settings: settings)
        for key in wanted {
            guard let block = blockIndex[key] else { continue }
            let range = (block * Self.blockVoxels)..<((block + 1) * Self.blockVoxels)
            copy.blockIndex[key] = copy.blockKeys.count
            copy.blockKeys.append(key)
            copy.tsdf.append(contentsOf: tsdf[range])
            copy.weights.append(contentsOf: weights[range])
        }
        return copy
    }

    // MARK: Integration

    func integrate(_ observation: DepthObservation) {
        guard observation.isValid else { return }
        let (metres, usable) = observation.usableDepth(depthMin: settings.depthMin, depthMax: settings.depthMax,
                                                       gradientCull: settings.gradientCull)
        allocate(observation, metres: metres, usable: usable)
        evictIfNeeded(cameraPosition: observation.cameraPosition)
        if integrateBlocks(observation, metres: metres, usable: usable) {
            framesIntegrated += 1
        }
    }

    /// Allocate every block within a truncation of a usable depth point,
    /// along the pixel's ray. Every second pixel each way is enough: blocks
    /// are eight voxels across, and neighbouring pixels a few millimetres
    /// apart at the subject's distance.
    private func allocate(_ observation: DepthObservation, metres: [Float], usable: [Bool]) {
        let width = observation.depth.width
        let height = observation.depth.height
        let rotation = DepthObservation.rotation(of: observation.cameraToWorld)
        let origin = observation.cameraPosition
        let blockSize = settings.voxelSize * Float(Self.blockSide)
        // Samples along the band no more than half a block apart
        let steps = max(Int((2 * settings.truncation / (blockSize * 0.5)).rounded(.up)), 1)

        var needed: Set<FusionBlockKey> = []
        for v in stride(from: 0, to: height, by: 2) {
            for u in stride(from: 0, to: width, by: 2) {
                let i = v * width + u
                guard usable[i] else { continue }
                // World direction of the pixel's ray, scaled so its camera depth is 1
                let opencv = SIMD3<Float>((Float(u) - observation.cx) / observation.fx,
                                          (Float(v) - observation.cy) / observation.fy, 1)
                let direction = rotation * DepthObservation.arkitAxes(opencv)
                for step in 0...steps {
                    let depth = metres[i] - settings.truncation + 2 * settings.truncation * Float(step) / Float(steps)
                    guard depth > 0 else { continue }
                    let key = FusionBlockKey(voxel: voxelIndex(of: origin + direction * depth))
                    if blockIndex[key] == nil {
                        needed.insert(key)
                    }
                }
            }
        }

        for key in needed {
            blockIndex[key] = blockKeys.count
            blockKeys.append(key)
        }
        tsdf.append(contentsOf: repeatElement(1, count: needed.count * Self.blockVoxels))
        weights.append(contentsOf: repeatElement(0, count: needed.count * Self.blockVoxels))
    }

    /// The editor's per-voxel update over every allocated block in view.
    /// Returns whether any voxel changed.
    private func integrateBlocks(_ observation: DepthObservation, metres: [Float], usable: [Bool]) -> Bool {
        let width = observation.depth.width
        let height = observation.depth.height
        let confidence = observation.depth.confidence
        let worldToCamera = observation.cameraToWorld.inverse
        let truncation = settings.truncation
        let depthMin = settings.depthMin
        let depthMax = settings.depthMax
        let voxelSize = settings.voxelSize
        let side = Self.blockSide
        let blockCount = blockKeys.count
        let keys = blockKeys
        let blockSpan = voxelSize * Float(side)

        var updatedBlocks = [Bool](repeating: false, count: blockCount)
        tsdf.withUnsafeMutableBufferPointer { tsdfBuffer in
            weights.withUnsafeMutableBufferPointer { weightBuffer in
                updatedBlocks.withUnsafeMutableBufferPointer { updatedBuffer in
                    // Each block writes only its own voxels and flag
                    nonisolated(unsafe) let tsdfOut = tsdfBuffer
                    nonisolated(unsafe) let weightOut = weightBuffer
                    nonisolated(unsafe) let updatedOut = updatedBuffer
                    DispatchQueue.concurrentPerform(iterations: blockCount) { block in
                        let first = keys[block].firstVoxel
                        let corner = SIMD3<Float>(Float(first.x), Float(first.y), Float(first.z)) * voxelSize
                        guard Self.blockMayBeInView(corner: corner, span: blockSpan, worldToCamera: worldToCamera,
                                                    observation: observation, depthMin: depthMin,
                                                    depthLimit: depthMax + truncation) else {
                            return
                        }

                        var updated = false
                        let base = block * Self.blockVoxels
                        for z in 0..<side {
                            for y in 0..<side {
                                for x in 0..<side {
                                    let center = corner + (SIMD3<Float>(Float(x), Float(y), Float(z)) + 0.5) * voxelSize
                                    let camera = worldToCamera * SIMD4<Float>(center, 1)
                                    // ARKit's camera looks down -Z, and its +Y is up where the pixel rows run down
                                    let voxelDepth = -camera.z
                                    guard voxelDepth > depthMin else { continue }
                                    let u = observation.fx * camera.x / voxelDepth + observation.cx
                                    let v = observation.fy * -camera.y / voxelDepth + observation.cy
                                    guard u > -1, u < Float(width) + 1, v > -1, v < Float(height) + 1 else { continue }
                                    let ui = Int(u.rounded())
                                    let vi = Int(v.rounded())
                                    guard ui >= 0, ui < width, vi >= 0, vi < height else { continue }
                                    let pixel = vi * width + ui
                                    guard usable[pixel] else { continue }

                                    let sdf = metres[pixel] - voxelDepth
                                    guard sdf > -truncation else { continue }
                                    let newWeight = DepthObservation.fusionWeight(confidence: confidence[pixel])
                                    let newTsdf = min(sdf / truncation, 1)
                                    let i = base + (z * side + y) * side + x
                                    let oldWeight = weightOut[i]
                                    tsdfOut[i] = (tsdfOut[i] * oldWeight + newTsdf * newWeight) / (oldWeight + newWeight)
                                    weightOut[i] = oldWeight + newWeight
                                    updated = true
                                }
                            }
                        }
                        updatedOut[block] = updated
                    }
                }
            }
        }

        var any = false
        for block in 0..<blockCount where updatedBlocks[block] {
            changed.insert(blockKeys[block])
            any = true
        }
        return any
    }

    /// Whether any of a block's voxels can project into the image inside the
    /// depth range: false only when the block lies wholly outside the range,
    /// or wholly in front of the camera and wholly off one side of the image
    private static func blockMayBeInView(corner: SIMD3<Float>, span: Float, worldToCamera: simd_float4x4,
                                         observation: DepthObservation, depthMin: Float, depthLimit: Float) -> Bool {
        var minDepth = Float.greatestFiniteMagnitude
        var maxDepth = -Float.greatestFiniteMagnitude
        var uMin = Float.greatestFiniteMagnitude
        var uMax = -Float.greatestFiniteMagnitude
        var vMin = Float.greatestFiniteMagnitude
        var vMax = -Float.greatestFiniteMagnitude
        for c in 0..<8 {
            let offset = SIMD3<Float>(Float(c & 1), Float((c >> 1) & 1), Float((c >> 2) & 1)) * span
            let camera = worldToCamera * SIMD4<Float>(corner + offset, 1)
            let depth = -camera.z
            minDepth = min(minDepth, depth)
            maxDepth = max(maxDepth, depth)
            if depth > 0 {
                let u = observation.fx * camera.x / depth + observation.cx
                let v = observation.fy * -camera.y / depth + observation.cy
                uMin = min(uMin, u)
                uMax = max(uMax, u)
                vMin = min(vMin, v)
                vMax = max(vMax, v)
            }
        }
        if maxDepth <= depthMin || minDepth > depthLimit {
            return false
        }
        // A corner behind the camera spreads the projection without bound
        if minDepth <= 0 {
            return true
        }
        let width = Float(observation.depth.width)
        let height = Float(observation.depth.height)
        return uMax > -1 && uMin < width + 1 && vMax > -1 && vMin < height + 1
    }

    // MARK: Eviction

    /// Past the cap, keep the nearest nine tenths of it, so eviction runs once
    /// in a while rather than on every frame at the cap
    private func evictIfNeeded(cameraPosition: SIMD3<Float>) {
        guard blockKeys.count > settings.maxBlocks else { return }
        let keepCount = max(settings.maxBlocks * 9 / 10, 1)
        let distances = blockKeys.map { key -> Float in
            let first = key.firstVoxel
            let center = (SIMD3<Float>(Float(first.x), Float(first.y), Float(first.z)) + 0.5 * Float(Self.blockSide))
                * settings.voxelSize
            return simd_distance_squared(center, cameraPosition)
        }
        let threshold = distances.sorted()[keepCount - 1]

        let blockKeysBeforeEviction = blockKeys
        var keptKeys: [FusionBlockKey] = []
        var keptTsdf: [Float] = []
        var keptWeights: [Float] = []
        keptKeys.reserveCapacity(keepCount)
        keptTsdf.reserveCapacity(keepCount * Self.blockVoxels)
        keptWeights.reserveCapacity(keepCount * Self.blockVoxels)
        for (block, key) in blockKeys.enumerated() where distances[block] <= threshold && keptKeys.count < keepCount {
            keptKeys.append(key)
            let range = (block * Self.blockVoxels)..<((block + 1) * Self.blockVoxels)
            keptTsdf.append(contentsOf: tsdf[range])
            keptWeights.append(contentsOf: weights[range])
        }
        blockKeys = keptKeys
        tsdf = keptTsdf
        weights = keptWeights
        blockIndex.removeAll(keepingCapacity: true)
        for (block, key) in blockKeys.enumerated() {
            blockIndex[key] = block
        }
        for key in blockKeysBeforeEviction where blockIndex[key] == nil {
            changed.insert(key)
        }
    }

    // MARK: Extraction

    /// The zero crossing as a mesh, over the given blocks or all of them.
    /// A block's cubes are the ones whose base voxel it holds, so they reach
    /// one voxel into the blocks after it on each axis. A cube is emitted only
    /// when all eight corners are observed: unlike the editor, which gives
    /// unobserved voxels their nearest observed sign and so closes an object's
    /// unseen back, an unseen side stays open, which is what tells the
    /// operator to walk there. Vertices on shared edges are welded across
    /// blocks, and normals are area weighted.
    func extractMesh(blocks: Set<FusionBlockKey>? = nil) -> FusionMesh {
        var mesh = FusionMesh()
        var edgeVertices: [SIMD4<Int32>: UInt32] = [:]
        let side = Self.blockSide
        let sampleSide = side + 1
        var field = [Float](repeating: 1, count: sampleSide * sampleSide * sampleSide)
        var observed = [Bool](repeating: false, count: field.count)

        // The block itself and the seven after it on the axes, by which of
        // x, y, z run past its last voxel: bit 0 x, bit 1 y, bit 2 z
        var neighbours = [Int?](repeating: nil, count: 8)
        for key in blocks.map(Array.init) ?? blockKeys {
            guard blockIndex[key] != nil else { continue }
            let first = key.firstVoxel
            for n in 0..<8 {
                let neighbour = FusionBlockKey(key.x + Int32(n & 1), key.y + Int32((n >> 1) & 1),
                                               key.z + Int32((n >> 2) & 1))
                neighbours[n] = blockIndex[neighbour]
            }

            // The block's samples and the first layer of the blocks after it,
            // read straight from the voxel arrays
            for z in 0..<sampleSide {
                let zPast = z == side ? 4 : 0
                let localZ = z == side ? 0 : z
                for y in 0..<sampleSide {
                    let yPast = y == side ? 2 : 0
                    let localY = y == side ? 0 : y
                    for x in 0..<sampleSide {
                        let s = (z * sampleSide + y) * sampleSide + x
                        if let block = neighbours[(x == side ? 1 : 0) | yPast | zPast] {
                            let i = block * Self.blockVoxels + (localZ * side + localY) * side + (x == side ? 0 : x)
                            field[s] = tsdf[i]
                            observed[s] = weights[i] > 0
                        } else {
                            field[s] = 1
                            observed[s] = false
                        }
                    }
                }
            }

            MarchingCubes.extract(field: field, observed: observed, sampleSide: sampleSide, cubesPerSide: side,
                                  firstVoxel: first, voxelSize: settings.voxelSize, edgeVertices: &edgeVertices,
                                  into: &mesh)
        }

        mesh.normals = Self.vertexNormals(mesh)
        return mesh
    }

    /// Area-weighted vertex normals, the editor's `MeshCleanup::computeVertexNormals`
    static func vertexNormals(_ mesh: FusionMesh) -> [SIMD3<Float>] {
        var normals = [SIMD3<Float>](repeating: .zero, count: mesh.vertices.count)
        for t in 0..<mesh.triangleCount {
            let a = Int(mesh.indices[t * 3])
            let b = Int(mesh.indices[t * 3 + 1])
            let c = Int(mesh.indices[t * 3 + 2])
            let faceNormal = simd_cross(mesh.vertices[b] - mesh.vertices[a], mesh.vertices[c] - mesh.vertices[a])
            normals[a] += faceNormal
            normals[b] += faceNormal
            normals[c] += faceNormal
        }
        return normals.map { simd_length($0) > 0 ? simd_normalize($0) : SIMD3<Float>(0, 0, 0) }
    }

    static func localIndex(_ local: SIMD3<Int32>) -> Int {
        (Int(local.z) * blockSide + Int(local.y)) * blockSide + Int(local.x)
    }
}

// MARK: - Marching cubes

/// The editor's `MarchingCubes` over a cube of samples: the same tables,
/// corner order, degenerate cube and triangle rules, and winding about
/// increasing field, which for a signed distance positive outside is the
/// outward normal.
enum MarchingCubes {
    /// Emit the cubes of a `sampleSide`-wide cube of samples whose base
    /// sample is voxel `firstVoxel`, `cubesPerSide` along each axis. Edge
    /// vertices are welded through `edgeVertices`, keyed by the global voxel
    /// of the edge's lower sample and the edge's axis, so cubes extracted in
    /// separate calls share them.
    static func extract(field: [Float], observed: [Bool], sampleSide: Int, cubesPerSide: Int,
                        firstVoxel: SIMD3<Int32>, voxelSize: Float,
                        edgeVertices: inout [SIMD4<Int32>: UInt32], into mesh: inout FusionMesh) {
        func sampleIndex(_ x: Int, _ y: Int, _ z: Int) -> Int { (z * sampleSide + y) * sampleSide + x }
        // Reused by every cube, rather than allocated per cube
        var edgeVertexIds = [UInt32](repeating: 0, count: 12)

        for z in 0..<cubesPerSide {
            for y in 0..<cubesPerSide {
                for x in 0..<cubesPerSide {
                    var cubeIndex = 0
                    var allObserved = true
                    for corner in 0..<8 {
                        let offset = MarchingCubesTables.cornerOffsets[corner]
                        let s = sampleIndex(x + Int(offset.x), y + Int(offset.y), z + Int(offset.z))
                        if !observed[s] {
                            allObserved = false
                            break
                        }
                        if field[s] < 0 {
                            cubeIndex |= 1 << corner
                        }
                    }
                    guard allObserved else { continue }
                    let edgeMask = Int(MarchingCubesTables.edgeTable[cubeIndex])
                    guard edgeMask != 0 else { continue }

                    // Skip the cube if any crossed edge has equal end values
                    var degenerate = false
                    for edge in 0..<12 where edgeMask & (1 << edge) != 0 {
                        let (offset, axis) = MarchingCubesTables.edgeOrigins[edge]
                        let low = SIMD3<Int>(x + Int(offset.x), y + Int(offset.y), z + Int(offset.z))
                        var high = low
                        high[axis] += 1
                        if field[sampleIndex(low.x, low.y, low.z)] == field[sampleIndex(high.x, high.y, high.z)] {
                            degenerate = true
                            break
                        }
                    }
                    guard !degenerate else { continue }

                    for edge in 0..<12 where edgeMask & (1 << edge) != 0 {
                        let (offset, axis) = MarchingCubesTables.edgeOrigins[edge]
                        let low = SIMD3<Int>(x + Int(offset.x), y + Int(offset.y), z + Int(offset.z))
                        let globalLow = firstVoxel &+ SIMD3<Int32>(Int32(low.x), Int32(low.y), Int32(low.z))
                        let key = SIMD4<Int32>(globalLow, Int32(axis))
                        if let existing = edgeVertices[key] {
                            edgeVertexIds[edge] = existing
                            continue
                        }

                        // From the lower sample, so both cubes sharing the edge
                        // compute the identical position
                        var high = low
                        high[axis] += 1
                        let lowValue = field[sampleIndex(low.x, low.y, low.z)]
                        let highValue = field[sampleIndex(high.x, high.y, high.z)]
                        let t = (0 - lowValue) / (highValue - lowValue)
                        var position = SIMD3<Float>(Float(globalLow.x), Float(globalLow.y), Float(globalLow.z)) + 0.5
                        position[axis] += t
                        let id = UInt32(mesh.vertices.count)
                        mesh.vertices.append(position * voxelSize)
                        edgeVertices[key] = id
                        edgeVertexIds[edge] = id
                    }

                    let triangles = MarchingCubesTables.triangleTable[cubeIndex]
                    for entry in stride(from: 0, to: triangles.count, by: 3) {
                        let a = edgeVertexIds[Int(triangles[entry])]
                        let b = edgeVertexIds[Int(triangles[entry + 1])]
                        let c = edgeVertexIds[Int(triangles[entry + 2])]
                        // Drop triangles collapsed by a corner sitting exactly on the surface
                        let pa = mesh.vertices[Int(a)]
                        let pb = mesh.vertices[Int(b)]
                        let pc = mesh.vertices[Int(c)]
                        if pa == pb || pb == pc || pa == pc {
                            continue
                        }
                        // Reversed from the table order to wind about increasing field
                        mesh.indices.append(a)
                        mesh.indices.append(c)
                        mesh.indices.append(b)
                    }
                }
            }
        }
    }
}
