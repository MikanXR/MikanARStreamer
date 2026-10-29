import os
import simd
import XCTest

/// The editor's `TsdfVolumeTests` cases ported to the sparse volume, so the
/// phone's fusion is held to the editor's rule, plus the parts the sparse
/// volume adds: allocation, erasure of specks, welding across blocks, open
/// unseen sides, eviction, and the changed-block set.
final class FusionVolumeTests: XCTestCase {

    private let imageWidth = 64
    private let imageHeight = 48
    private let focalLength: Float = 50
    /// The editor test's grid: 2 cm voxels and an 8 cm truncation. Voxel
    /// centres sit at z = 0.99 and 1.01, either side of the plane at z = 1.
    private let settings = FusionSettings(voxelSize: 0.02, truncation: 0.08)
    private let planeZ: Float = 1

    /// Camera to world in ARKit's camera axes for a camera at eye looking at target
    private func lookAt(_ eye: SIMD3<Float>, _ target: SIMD3<Float>) -> simd_float4x4 {
        let forward = simd_normalize(target - eye)
        var up = SIMD3<Float>(0, 1, 0)
        if abs(simd_dot(forward, up)) > 0.99 {
            up = SIMD3<Float>(0, 0, 1)
        }
        let right = simd_normalize(simd_cross(forward, up))
        let cameraUp = simd_cross(right, forward)
        return simd_float4x4(SIMD4<Float>(right, 0), SIMD4<Float>(cameraUp, 0), SIMD4<Float>(-forward, 0),
                             SIMD4<Float>(eye, 1))
    }

    /// A view rendered by `depthAt`, which gives the camera-axis depth along a
    /// world ray from the eye (direction scaled to camera depth 1), or nil
    private func render(_ cameraToWorld: simd_float4x4,
                        _ depthAt: (_ eye: SIMD3<Float>, _ direction: SIMD3<Float>, _ u: Int, _ v: Int) -> Float?)
        -> DepthObservation {
        let cx = Float(imageWidth - 1) * 0.5
        let cy = Float(imageHeight - 1) * 0.5
        let eye = DepthObservation.position(of: cameraToWorld)
        let rotation = DepthObservation.rotation(of: cameraToWorld)
        var millimetres = [UInt16](repeating: 0, count: imageWidth * imageHeight)
        for v in 0..<imageHeight {
            for u in 0..<imageWidth {
                let opencv = SIMD3<Float>((Float(u) - cx) / focalLength, (Float(v) - cy) / focalLength, 1)
                let direction = rotation * DepthObservation.arkitAxes(opencv)
                if let depth = depthAt(eye, direction, u, v) {
                    millimetres[v * imageWidth + u] = DepthFrame.millimetres(fromMetres: depth)
                }
            }
        }
        let depth = DepthFrame(width: imageWidth, height: imageHeight, depthMillimetres: millimetres,
                               confidence: [UInt8](repeating: 2, count: imageWidth * imageHeight))
        return DepthObservation(depth: depth, cameraToWorld: cameraToWorld, fx: focalLength, fy: focalLength,
                                cx: cx, cy: cy)
    }

    private func planeView(_ cameraToWorld: simd_float4x4, z: Float) -> DepthObservation {
        render(cameraToWorld) { eye, direction, _, _ in
            guard abs(direction.z) > 1e-9 else { return nil }
            let t = (z - eye.z) / direction.z
            return t > 0 ? t : nil
        }
    }

    private func sphereView(_ cameraToWorld: simd_float4x4, center: SIMD3<Float>, radius: Float) -> DepthObservation {
        render(cameraToWorld) { eye, direction, _, _ in
            let eyeToCenter = eye - center
            let a = simd_dot(direction, direction)
            let b = 2 * simd_dot(direction, eyeToCenter)
            let c = simd_dot(eyeToCenter, eyeToCenter) - radius * radius
            let discriminant = b * b - 4 * a * c
            guard discriminant >= 0 else { return nil }
            let t = (-b - discriminant.squareRoot()) / (2 * a)
            return t > 0 ? t : nil
        }
    }

    /// The unbounded plane z = 1 fused from three cameras near the origin
    /// looking along +Z, two of them offset and one slightly tilted
    private func fusedPlane() -> FusionVolume {
        let volume = FusionVolume(settings: settings)
        for (eye, target) in [(SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 0, 1)),
                              (SIMD3<Float>(0.15, 0.05, 0.05), SIMD3<Float>(0.15, 0.05, 1)),
                              (SIMD3<Float>(-0.1, 0.08, -0.05), SIMD3<Float>(-0.08, 0.06, 1))] {
            volume.integrate(planeView(lookAt(eye, target), z: planeZ))
        }
        return volume
    }

    private func componentCount(_ mesh: FusionMesh) -> Int {
        var parent = Array(0..<mesh.vertices.count)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        for t in 0..<mesh.triangleCount {
            let a = find(Int(mesh.indices[t * 3]))
            for k in 1...2 {
                let b = find(Int(mesh.indices[t * 3 + k]))
                if a != b { parent[b] = a }
            }
        }
        return Set((0..<mesh.vertices.count).map(find)).count
    }

    // MARK: - The editor's cases

    func testMarchingCubesMeshesAnAnalyticSphereOutwardAndWelded() {
        let size = 40
        let voxelSize: Float = 0.02
        let radius: Float = 0.3
        // Voxel -20 is centred on -0.39, the editor test's grid origin
        let first = SIMD3<Int32>(repeating: -20)
        var field = [Float](repeating: 0, count: size * size * size)
        for z in 0..<size {
            for y in 0..<size {
                for x in 0..<size {
                    let index = first &+ SIMD3<Int32>(Int32(x), Int32(y), Int32(z))
                    let position = (SIMD3<Float>(Float(index.x), Float(index.y), Float(index.z)) + 0.5) * voxelSize
                    field[(z * size + y) * size + x] = simd_length(position) - radius
                }
            }
        }
        var mesh = FusionMesh()
        var edges: [SIMD4<Int32>: UInt32] = [:]
        MarchingCubes.extract(field: field, observed: [Bool](repeating: true, count: field.count), sampleSide: size,
                              cubesPerSide: size - 1, firstVoxel: first, voxelSize: voxelSize,
                              edgeVertices: &edges, into: &mesh)

        XCTAssertGreaterThan(mesh.triangleCount, 0)
        XCTAssertTrue(mesh.vertices.allSatisfy { abs(simd_length($0) - radius) <= voxelSize * 0.5 })
        for t in 0..<mesh.triangleCount {
            let a = mesh.vertices[Int(mesh.indices[t * 3])]
            let b = mesh.vertices[Int(mesh.indices[t * 3 + 1])]
            let c = mesh.vertices[Int(mesh.indices[t * 3 + 2])]
            XCTAssertGreaterThan(simd_dot(simd_cross(b - a, c - a), (a + b + c) / 3), 0, "triangle \(t) wound inward")
        }
        XCTAssertLessThan(Double(mesh.vertices.count), 1.5 * Double(mesh.triangleCount), "edge vertices not welded")
    }

    func testFlyingPixelCullDropsBothPixelsOfEveryBadPair() {
        // One pixel 20 percent deeper than a flat field drops itself and its
        // four 4-neighbours, and nothing else
        let size = 8
        var metres = [Float](repeating: 1, count: size * size)
        metres[4 * size + 3] = 1.2
        let keep = DepthObservation.cullFlyingPixels(metres: metres, width: size, height: size, threshold: 0.08)
        for y in 0..<size {
            for x in 0..<size {
                XCTAssertEqual(keep[y * size + x], abs(x - 3) + abs(y - 4) > 1, "pixel (\(x), \(y))")
            }
        }
    }

    func testPlaneFusedFromThreePosesMeshesOntoThePlane() {
        let volume = fusedPlane()
        XCTAssertEqual(volume.framesIntegrated, 3)

        // The field crosses zero between the voxel centres either side of the plane
        let near = volume.voxel(volume.voxelIndex(of: SIMD3<Float>(0, 0, 0.99)))
        let far = volume.voxel(volume.voxelIndex(of: SIMD3<Float>(0, 0, 1.01)))
        XCTAssertGreaterThan(near?.tsdf ?? -1, 0)
        XCTAssertLessThan(far?.tsdf ?? 1, 0)

        let mesh = volume.extractMesh()
        XCTAssertGreaterThan(mesh.triangleCount, 100)
        XCTAssertTrue(mesh.vertices.allSatisfy { abs($0.z - planeZ) <= settings.voxelSize * 0.25 })
        let normalSum = mesh.normals.reduce(SIMD3<Float>(repeating: 0), +)
        XCTAssertGreaterThan(-normalSum.z / simd_length(normalSum), 0.99, "normals do not face the cameras")
    }

    func testSphereFusedFromSixPosesMeshesOntoTheSphere() {
        let volume = FusionVolume(settings: settings)
        let radius: Float = 0.25
        let distance: Float = 0.9
        for eye in [SIMD3<Float>(distance, 0, 0), SIMD3<Float>(-distance, 0, 0), SIMD3<Float>(0, 0, distance),
                    SIMD3<Float>(0, 0, -distance), SIMD3<Float>(0, distance, 0), SIMD3<Float>(0, -distance, 0)] {
            volume.integrate(sphereView(lookAt(eye, .zero), center: .zero, radius: radius))
        }
        let mesh = volume.extractMesh()
        XCTAssertGreaterThan(mesh.triangleCount, 0)

        // The projective distance thickens the surface where a camera sees it
        // at a grazing angle, so single vertices stand up to half a voxel
        // proud; the mean stays well under a quarter voxel
        let errors = mesh.vertices.map { abs(simd_length($0) - radius) }
        let meanError = errors.reduce(0, +) / Float(errors.count)
        XCTAssertLessThan(meanError, settings.voxelSize * 0.25)
        XCTAssertLessThan(errors.max() ?? 0, settings.voxelSize)
        let outward = zip(mesh.vertices, mesh.normals).map { simd_dot($1, simd_normalize($0)) }
        XCTAssertGreaterThan(outward.reduce(0, +) / Float(outward.count), 0.9)

        // About two triangles per voxel face of the sphere's area
        let voxelFaces = 4 * Float.pi * radius * radius / (settings.voxelSize * settings.voxelSize)
        XCTAssertGreaterThan(Float(mesh.triangleCount), voxelFaces)
        XCTAssertLessThan(Float(mesh.triangleCount), 5 * voxelFaces)
    }

    func testNoBackShellFormsBehindAFusedPlane() {
        let mesh = fusedPlane().extractMesh()
        XCTAssertFalse(mesh.vertices.isEmpty)
        XCTAssertTrue(mesh.vertices.allSatisfy { $0.z <= planeZ + settings.voxelSize })
    }

    // MARK: - The sparse volume's own parts

    func testLaterFramesEraseASpeckInEmptySpace() {
        let volume = FusionVolume(settings: settings)
        let camera = lookAt(.zero, SIMD3<Float>(0, 0, 1))
        // One frame with a 10 x 10 pixel patch of bad depth 40 cm short of the plane
        volume.integrate(render(camera) { eye, direction, u, v in
            let t = (self.planeZ - eye.z) / direction.z
            return (27..<37).contains(u) && (19..<29).contains(v) ? t - 0.4 : t
        })
        XCTAssertTrue(volume.extractMesh().vertices.contains { $0.z < 0.7 }, "the speck should mesh at first")

        for eye in [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0.05, 0, 0), SIMD3<Float>(0, 0.05, 0)] {
            volume.integrate(planeView(lookAt(eye, eye + SIMD3<Float>(0, 0, 1)), z: planeZ))
        }
        let mesh = volume.extractMesh()
        XCTAssertFalse(mesh.vertices.contains { $0.z < 0.9 }, "frames that see through the speck erase it")
        XCTAssertTrue(mesh.vertices.contains { abs($0.z - planeZ) < 0.01 })
    }

    func testBlocksAreAllocatedOnlyNearSurfaces() {
        let volume = fusedPlane()
        let blockSize = settings.voxelSize * Float(FusionVolume.blockSide)
        XCTAssertGreaterThan(volume.blockCount, 0)
        for key in volume.blockKeys {
            let lo = Float(key.z) * blockSize
            XCTAssertLessThanOrEqual(lo, planeZ + settings.truncation)
            XCTAssertGreaterThanOrEqual(lo + blockSize, planeZ - settings.truncation)
        }
    }

    func testExtractionWeldsAcrossBlocks() {
        let volume = fusedPlane()
        let mesh = volume.extractMesh()
        // The plane spans many blocks and still comes out one welded sheet
        XCTAssertGreaterThan(Set(volume.blockKeys.map { SIMD2($0.x, $0.y) }).count, 4)
        XCTAssertEqual(componentCount(mesh), 1)
        XCTAssertLessThan(Double(mesh.vertices.count), 1.5 * Double(mesh.triangleCount))
    }

    func testAnUnseenSideStaysOpen() {
        // A sphere seen from +Z only: its far side is never observed, so no
        // surface is invented there, where the editor's sign fill closes it
        let volume = FusionVolume(settings: settings)
        volume.integrate(sphereView(lookAt(SIMD3<Float>(0, 0, 0.9), .zero), center: .zero, radius: 0.25))
        let mesh = volume.extractMesh()
        XCTAssertGreaterThan(mesh.triangleCount, 0)
        XCTAssertFalse(mesh.vertices.contains { $0.z < -0.05 })
    }

    func testEvictionKeepsTheNearestBlocks() {
        var small = settings
        small.maxBlocks = 20
        let volume = FusionVolume(settings: small)
        let eye = SIMD3<Float>(0.3, 0, 0)
        volume.integrate(planeView(lookAt(eye, eye + SIMD3<Float>(0, 0, 1)), z: planeZ))
        XCTAssertLessThanOrEqual(volume.blockCount, 20)
        XCTAssertGreaterThan(volume.blockCount, 0)
        // Every block left is still reachable through the index
        XCTAssertTrue(volume.blockKeys.allSatisfy { volume.voxel($0.firstVoxel) != nil })
    }

    func testChangedBlocksCoverTheChangeOnce() {
        let volume = fusedPlane()
        let changed = volume.takeChangedBlocks()
        XCTAssertFalse(changed.isEmpty)
        XCTAssertTrue(Set(volume.blockKeys).isSuperset(of: changed))
        XCTAssertEqual(volume.extractMesh(blocks: changed).triangleCount, volume.extractMesh().triangleCount)
        XCTAssertTrue(volume.takeChangedBlocks().isEmpty)

        // A camera looking away from the plane changes nothing
        volume.integrate(planeView(lookAt(.zero, SIMD3<Float>(0, 0, -1)), z: -planeZ))
        XCTAssertFalse(volume.takeChangedBlocks().contains { Float($0.z) >= 0 })
    }

    func testRegionsTogetherMakeTheWholeMesh() {
        let volume = fusedPlane()
        let whole = volume.extractMesh().triangleCount
        let regions = FusionWorker.changedRegionMeshes(of: volume)
        XCTAssertGreaterThan(regions.count, 1)
        XCTAssertEqual(regions.reduce(0) { $0 + $1.triangleCount }, whole)
        for region in regions {
            XCTAssertEqual(region.positions.count, region.vertexCount * 12)
            XCTAssertEqual(region.normals.count, region.vertexCount * 12)
            XCTAssertEqual(region.indices.count, region.triangleCount * 12)
        }
        XCTAssertTrue(FusionWorker.changedRegionMeshes(of: volume).isEmpty)
    }

    func testRegionsFloorNegativeBlocks() {
        XCTAssertEqual(FusionWorker.region(of: FusionBlockKey(-1, 0, 4)), FusionBlockKey(-1, 0, 1))
        XCTAssertEqual(FusionWorker.region(of: FusionBlockKey(-4, -5, 3)), FusionBlockKey(-1, -2, 0))
    }

    func testEvictedBlocksEmptyTheirRegions() {
        var small = settings
        small.maxBlocks = 40
        let volume = FusionVolume(settings: small)
        volume.integrate(planeView(lookAt(.zero, SIMD3<Float>(0, 0, 1)), z: planeZ))
        let before = FusionWorker.changedRegionMeshes(of: volume)
        XCTAssertTrue(before.contains { $0.triangleCount > 0 })

        // Far enough away that every block of the first plane is evicted
        let far = SIMD3<Float>(0, 0, -5)
        volume.integrate(planeView(lookAt(far, far - SIMD3<Float>(0, 0, 1)), z: -6))
        let after = FusionWorker.changedRegionMeshes(of: volume)
        let emptied = Set(after.filter { $0.triangleCount == 0 }.map(\.region))
        XCTAssertTrue(before.filter { $0.triangleCount > 0 }.allSatisfy { emptied.contains($0.region) })
    }

    func testACopyExtractsItsBlocksAsTheVolumeDoes() {
        let volume = fusedPlane()
        let some = Set(volume.blockKeys.prefix(12))
        let copy = volume.copy(of: some)
        let fromVolume = volume.extractMesh(blocks: some)
        XCTAssertGreaterThan(fromVolume.triangleCount, 0)
        XCTAssertEqual(copy.extractMesh(blocks: some).vertices, fromVolume.vertices)
        XCTAssertEqual(copy.extractMesh(blocks: some).indices, fromVolume.indices)

        // The copy stays as it was while the volume integrates on
        let before = copy.extractMesh(blocks: some).vertices
        volume.integrate(planeView(lookAt(SIMD3<Float>(0, 0, 0.5), SIMD3<Float>(0, 0, 1)), z: planeZ + 0.03))
        XCTAssertEqual(copy.extractMesh(blocks: some).vertices, before)
    }

    func testTheWorkerDrawsATakeAndClearsItWhenItEnds() {
        let worker = FusionWorker()
        let calls = OSAllocatedUnfairLock(initialState: [(triangles: Int, reset: Bool)]())
        worker.onRegions = { regions, reset in
            calls.withLock { $0.append((regions.reduce(0) { $0 + $1.triangleCount }, reset)) }
        }
        func waitFor(_ condition: () -> Bool) {
            for _ in 0..<500 where !condition() {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        worker.configure(active: true, settings: settings)
        worker.submit(planeView(lookAt(.zero, SIMD3<Float>(0, 0, 1)), z: planeZ))
        waitFor { calls.withLock { $0.contains { $0.triangles > 0 } } }
        XCTAssertTrue(calls.withLock { $0.contains { $0.triangles > 0 } }, "the first frame's mesh arrives")
        XCTAssertGreaterThan(worker.stats.triangles, 0)

        worker.configure(active: false, settings: settings)
        waitFor { calls.withLock { $0.last?.reset == true && $0.filter(\.reset).count == 2 } }
        XCTAssertEqual(calls.withLock { $0.last?.reset }, true, "the take's end clears what was drawn")
        XCTAssertFalse(worker.stats.active)
        worker.submit(planeView(lookAt(.zero, SIMD3<Float>(0, 0, 1)), z: planeZ))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(calls.withLock { $0.last?.reset }, true, "nothing is fused once stopped")
    }

    func testPresetsAreTheEditors() {
        XCTAssertEqual(FusionSettings.tabletop.voxelSize, 0.008)
        XCTAssertEqual(FusionSettings.tabletop.truncation, 0.032)
        XCTAssertEqual(FusionSettings.room.voxelSize, 0.015)
        XCTAssertEqual(FusionSettings.room.truncation, 0.06)
    }
}
