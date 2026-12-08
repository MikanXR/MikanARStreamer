import AVFoundation
import SwiftUI
import UIKit

/// The return feed's picture: a view whose layer hosts the decoder's display layer.
struct ReturnFeedView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeUIView(context: Context) -> ReturnFeedHostView {
        let view = ReturnFeedHostView()
        view.backgroundColor = .black
        view.attach(displayLayer)
        return view
    }

    func updateUIView(_ view: ReturnFeedHostView, context: Context) {
        view.attach(displayLayer)
    }
}

final class ReturnFeedHostView: UIView {
    private weak var hosted: AVSampleBufferDisplayLayer?

    func attach(_ displayLayer: AVSampleBufferDisplayLayer) {
        guard hosted !== displayLayer else { return }
        hosted?.removeFromSuperlayer()
        hosted = displayLayer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = bounds
        layer.addSublayer(displayLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        hosted?.frame = bounds
    }
}
