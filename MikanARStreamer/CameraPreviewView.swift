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

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = true
        // Nothing is rendered into the scene; this is a camera feed with ARKit's
        // own debug overlays on top.
        view.scene = SCNScene()
        applyDebugOptions(to: view)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {
        // Reassigned defensively: a session recreated underneath us would
        // otherwise leave the view showing a dead feed.
        if view.session !== session {
            view.session = session
        }
        applyDebugOptions(to: view)
    }

    private func applyDebugOptions(to view: ARSCNView) {
        view.debugOptions = showFeaturePoints ? [ARSCNDebugOptions.showFeaturePoints] : []
        view.showsStatistics = showStatistics
    }
}
