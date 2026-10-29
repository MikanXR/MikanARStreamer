import ARKit
import SwiftUI

/// Live camera preview backed by the streaming session's own `ARSession`.
///
/// The session is assigned rather than created: `ARCaptureController` owns it,
/// runs it with a configuration chosen for the target frame rate, and is the only
/// thing that should call `run`/`pause`. An `ARSCNView` left to make its own
/// session would run a second `ARWorldTrackingConfiguration` against the same
/// camera, so the view here is a viewport onto the existing one and nothing more.
struct CameraPreviewView: UIViewRepresentable {
    let session: ARSession
    var showFeaturePoints: Bool
    var showStatistics: Bool
    /// Drawn in the scene, whose root is ARKit's world origin: the live mesh,
    /// which sits on the surfaces it was fused from
    var overlayNode: SCNNode? = nil

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = true
        // The scene holds only the live mesh; this is a camera feed with
        // ARKit's own debug overlays and that mesh on top.
        view.scene = SCNScene()
        attachOverlay(to: view)
        applyDebugOptions(to: view)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {
        // Reassigned defensively: a session recreated underneath us would
        // otherwise leave the view showing a dead feed.
        if view.session !== session {
            view.session = session
        }
        attachOverlay(to: view)
        applyDebugOptions(to: view)
    }

    private func attachOverlay(to view: ARSCNView) {
        guard let overlayNode, overlayNode.parent !== view.scene.rootNode else { return }
        overlayNode.removeFromParentNode()
        view.scene.rootNode.addChildNode(overlayNode)
    }

    private func applyDebugOptions(to view: ARSCNView) {
        view.debugOptions = showFeaturePoints ? [ARSCNDebugOptions.showFeaturePoints] : []
        view.showsStatistics = showStatistics
    }
}
