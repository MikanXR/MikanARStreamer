import CoreGraphics
import Foundation
import UIKit

/// Renders ArUco markers from the ``ArucoDictionary`` codebook.
///
/// The same bitmap serves both purposes the origin flow needs: it is what gets
/// printed, and it is what an `ARReferenceImage` is built from so ARKit can find
/// that printed sheet again. Drawing it here rather than bundling PNGs keeps any
/// dictionary id available without shipping 250 images.
enum MarkerImage {

    /// A marker is drawn with a one-cell black quiet border, so a 6x6 marker
    /// occupies an 8x8 grid. This matches OpenCV's `generateImageMarker` with
    /// `borderBits = 1`, which is what MikanXR prints.
    static let borderCells = 1

    /// Total grid edge in cells, border included.
    static var gridCells: Int { ArucoDictionary.markerSize + 2 * borderCells }

    /// Render marker `id` as a square bitmap `pixels` on a side.
    ///
    /// The side is rounded down to a whole number of cells so every cell lands on
    /// an exact pixel boundary. A fractional cell size would soften the edges,
    /// and marker detection keys on exactly those edges.
    /// - Parameter whiteMarginCells: cells of white paper drawn outside the black
    ///   border. A printed sheet always has some, and a reference image ARKit is
    ///   matching against a photograph of that sheet should include it, since the
    ///   outer boundary is one of the few strong features a marker offers.
    static func render(id: Int, pixels: Int, whiteMarginCells: Int = 0) -> UIImage? {
        guard ArucoDictionary.bits(forId: id) != nil else { return nil }

        let margin = max(0, whiteMarginCells)
        let cells = gridCells + 2 * margin
        let cellPixels = max(1, pixels / cells)
        let side = cellPixels * cells

        let format = UIGraphicsImageRendererFormat()
        // Scale 1 so `pixels` means pixels rather than points; the caller is
        // choosing a print or detection resolution, not a screen size.
        format.scale = 1
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        return renderer.image { context in
            let cg = context.cgContext

            // White paper first, then the marker's black border on top of it.
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))

            let markerOrigin = margin * cellPixels
            let markerSide = gridCells * cellPixels
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(x: markerOrigin, y: markerOrigin, width: markerSide, height: markerSide))

            cg.setFillColor(UIColor.white.cgColor)
            for row in 0..<ArucoDictionary.markerSize {
                for column in 0..<ArucoDictionary.markerSize {
                    guard ArucoDictionary.isWhite(id: id, row: row, column: column) == true else { continue }
                    let rect = CGRect(
                        x: (column + borderCells + margin) * cellPixels,
                        y: (row + borderCells + margin) * cellPixels,
                        width: cellPixels,
                        height: cellPixels
                    )
                    cg.fill(rect)
                }
            }
        }
    }
}
