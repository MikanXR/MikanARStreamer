import Foundation
import SceneKit

/// The live fused mesh drawn over the camera view, one node per region of
/// the volume, in the preview's SceneKit scene, whose root is ARKit's world
/// origin, so the mesh sits on the surfaces it was fused from. It draws as an
/// opaque grey surface shaded by its facing to the camera, so its shape
/// reads without any light in the scene. Opaque reads better than
/// translucent: the camera image behind a translucent mesh blurs its
/// shape. Back faces are culled, and the mesh is depth tested against itself.
///
/// Main thread only, apart from construction.
final class FusionOverlay: @unchecked Sendable {
    let node = SCNNode()
    private var regionNodes: [FusionBlockKey: SCNNode] = [:]
    private let material: SCNMaterial

    init() {
        node.name = "fusion"
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor(white: 0.85, alpha: 1)
        material.cullMode = .back
        material.isDoubleSided = false
        // A headlight: the view-space normal's z is its facing to the camera
        material.shaderModifiers = [
            .surface: "float facing = max(_surface.normal.z, 0.0);\n"
                + "_surface.diffuse.rgb *= 0.25 + 0.75 * facing;"
        ]
        self.material = material
    }

    var isVisible: Bool {
        get { !node.isHidden }
        set { node.isHidden = !newValue }
    }

    var triangleCount: Int {
        regionNodes.values.reduce(0) { $0 + ($1.geometry?.elements.first?.primitiveCount ?? 0) }
    }

    func update(_ regions: [FusionRegionMesh]) {
        for region in regions {
            guard region.triangleCount > 0 else {
                regionNodes.removeValue(forKey: region.region)?.removeFromParentNode()
                continue
            }
            let geometry = makeGeometry(region)
            if let existing = regionNodes[region.region] {
                existing.geometry = geometry
            } else {
                let regionNode = SCNNode(geometry: geometry)
                node.addChildNode(regionNode)
                regionNodes[region.region] = regionNode
            }
        }
    }

    func clear() {
        for regionNode in regionNodes.values {
            regionNode.removeFromParentNode()
        }
        regionNodes.removeAll()
    }

    private func makeGeometry(_ region: FusionRegionMesh) -> SCNGeometry {
        let stride = MemoryLayout<Float>.size * 3
        let positions = SCNGeometrySource(data: region.positions, semantic: .vertex, vectorCount: region.vertexCount,
                                          usesFloatComponents: true, componentsPerVector: 3,
                                          bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0, dataStride: stride)
        let normals = SCNGeometrySource(data: region.normals, semantic: .normal, vectorCount: region.vertexCount,
                                        usesFloatComponents: true, componentsPerVector: 3,
                                        bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0, dataStride: stride)
        let element = SCNGeometryElement(data: region.indices, primitiveType: .triangles,
                                         primitiveCount: region.triangleCount, bytesPerIndex: MemoryLayout<UInt32>.size)
        let geometry = SCNGeometry(sources: [positions, normals], elements: [element])
        geometry.materials = [material]
        return geometry
    }
}

/// The live fusion of a Track Camera take: the worker that fuses the take's
/// depth and the overlay that draws its mesh. The session that owns the
/// capture configures it when a take starts and ends. Nothing of it is
/// written into the capture: the editor fuses its own mesh from the take.
final class FusionSession: @unchecked Sendable {
    let worker = FusionWorker()
    let overlay = FusionOverlay()

    init() {
        let overlay = overlay
        worker.onRegions = { regions, reset in
            DispatchQueue.main.async {
                if reset {
                    overlay.clear()
                }
                overlay.update(regions)
            }
        }
    }
}
