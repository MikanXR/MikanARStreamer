import Foundation
import UIKit
import XCTest

/// Checks that a rendered marker actually carries the bits the codebook says.
///
/// The codebook being right (``ArucoDictionaryTests``) is not enough on its own:
/// a printed sheet is only readable if the renderer also places those bits in the
/// right cells, the right way up, inside the black border OpenCV expects. These
/// tests read the rendered pixels back rather than trusting the drawing code.
final class MarkerImageTests: XCTestCase {

    /// Sample the colour at the centre of grid cell (row, column), counting the
    /// black border as part of the grid.
    private func cellIsWhite(_ image: UIImage, row: Int, column: Int, margin: Int = 0) -> Bool? {
        guard let cgImage = image.cgImage else { return nil }

        let cells = MarkerImage.gridCells + 2 * margin
        let cellPixels = cgImage.width / cells
        let x = column * cellPixels + cellPixels / 2
        let y = row * cellPixels + cellPixels / 2

        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }

        // CGContext's origin is bottom-left while the rendered marker's row 0 is
        // its top row, so the vertical offset is measured from the bottom.
        // Without this the sample reads a vertically mirrored image, which a
        // symmetric border would never reveal.
        let flippedY = cgImage.height - 1 - y
        context.draw(cgImage, in: CGRect(x: -x, y: -flippedY, width: cgImage.width, height: cgImage.height))
        return pixel[0] > 127
    }

    func testRenderedSizeIsAWholeNumberOfCells() throws {
        let image = try XCTUnwrap(MarkerImage.render(id: 0, pixels: 512))
        let cgImage = try XCTUnwrap(image.cgImage)

        XCTAssertEqual(cgImage.width, cgImage.height)
        // Rounded down to whole cells so every cell edge lands on a pixel
        // boundary; detection keys on exactly those edges.
        XCTAssertEqual(cgImage.width % MarkerImage.gridCells, 0)
        XCTAssertLessThanOrEqual(cgImage.width, 512)
    }

    func testBorderIsBlack() throws {
        let image = try XCTUnwrap(MarkerImage.render(id: 0, pixels: 512))
        let last = MarkerImage.gridCells - 1

        for index in 0..<MarkerImage.gridCells {
            XCTAssertEqual(cellIsWhite(image, row: 0, column: index), false, "top edge \(index)")
            XCTAssertEqual(cellIsWhite(image, row: last, column: index), false, "bottom edge \(index)")
            XCTAssertEqual(cellIsWhite(image, row: index, column: 0), false, "left edge \(index)")
            XCTAssertEqual(cellIsWhite(image, row: index, column: last), false, "right edge \(index)")
        }
    }

    func testDataCellsMatchTheCodebook() throws {
        // Not just id 0: a transposed or flipped render would still match a
        // symmetric marker by luck, so check several.
        for id in [0, 1, 2, 42, 249] {
            let image = try XCTUnwrap(MarkerImage.render(id: id, pixels: 512), "id \(id)")

            for row in 0..<ArucoDictionary.markerSize {
                for column in 0..<ArucoDictionary.markerSize {
                    let expected = ArucoDictionary.isWhite(id: id, row: row, column: column)
                    let actual = cellIsWhite(
                        image,
                        row: row + MarkerImage.borderCells,
                        column: column + MarkerImage.borderCells
                    )
                    XCTAssertEqual(actual, expected, "id \(id) cell (\(row), \(column))")
                }
            }
        }
    }

    func testWhiteMarginSurroundsTheBlackBorder() throws {
        let margin = 1
        let image = try XCTUnwrap(MarkerImage.render(id: 0, pixels: 512, whiteMarginCells: margin))
        let cells = MarkerImage.gridCells + 2 * margin

        // Outermost ring is paper.
        for index in 0..<cells {
            XCTAssertEqual(cellIsWhite(image, row: 0, column: index, margin: margin), true, "top \(index)")
            XCTAssertEqual(cellIsWhite(image, row: cells - 1, column: index, margin: margin), true, "bottom \(index)")
        }
        // The ring inside it is still the marker's black border.
        XCTAssertEqual(cellIsWhite(image, row: margin, column: margin, margin: margin), false)
    }

    func testUnknownIdRendersNothing() {
        XCTAssertNil(MarkerImage.render(id: -1, pixels: 512))
        XCTAssertNil(MarkerImage.render(id: 250, pixels: 512))
    }
}
