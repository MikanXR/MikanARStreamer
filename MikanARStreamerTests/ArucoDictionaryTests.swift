import Foundation
import XCTest

/// Guards the embedded `DICT_6X6_250` codebook against the real OpenCV one.
///
/// The editor detects markers with OpenCV, so a wrong table here produces sheets
/// that print and look plausible but that MikanXR can never read. The fixtures
/// below were read out of `cv2.aruco.getPredefinedDictionary(DICT_6X6_250)`
/// rather than derived by hand, which is the only thing that makes them evidence.
final class ArucoDictionaryTests: XCTestCase {

    func testDictionaryIsComplete() {
        XCTAssertEqual(ArucoDictionary.count, 250)
        XCTAssertEqual(ArucoDictionary.markerSize, 6)
    }

    func testKnownMarkerBitsMatchOpenCV() {
        // Packed row-major, most significant bit first, 1 meaning a white cell.
        XCTAssertEqual(ArucoDictionary.bits(forId: 0), 0x1_E3DD_82A6)
        XCTAssertEqual(ArucoDictionary.bits(forId: 1), 0x0_EFBA_3891)
        XCTAssertEqual(ArucoDictionary.bits(forId: 2), 0x1_5907_EACD)
        XCTAssertEqual(ArucoDictionary.bits(forId: 249), 0x7_03D3_8A60)
    }

    func testMarkerZeroGridMatchesOpenCV() {
        // The grid OpenCV renders for id 0, transcribed row by row.
        let expected = [
            [0, 0, 0, 1, 1, 1],
            [1, 0, 0, 0, 1, 1],
            [1, 1, 0, 1, 1, 1],
            [0, 1, 1, 0, 0, 0],
            [0, 0, 1, 0, 1, 0],
            [1, 0, 0, 1, 1, 0],
        ]

        for row in 0..<6 {
            for column in 0..<6 {
                XCTAssertEqual(
                    ArucoDictionary.isWhite(id: 0, row: row, column: column),
                    expected[row][column] == 1,
                    "cell (\(row), \(column))"
                )
            }
        }
    }

    func testOutOfRangeIdsAreRejected() {
        XCTAssertNil(ArucoDictionary.bits(forId: -1))
        XCTAssertNil(ArucoDictionary.bits(forId: 250))
        XCTAssertNil(ArucoDictionary.isWhite(id: 0, row: 6, column: 0))
        XCTAssertNil(ArucoDictionary.isWhite(id: 0, row: 0, column: -1))
    }

    func testEveryMarkerUsesOnlyThirtySixBits() {
        // A value above 2^36 would mean the packing overflowed its grid.
        for id in 0..<ArucoDictionary.count {
            let bits = ArucoDictionary.bits(forId: id)
            XCTAssertNotNil(bits, "id \(id)")
            XCTAssertLessThan(bits ?? .max, 1 << 36, "id \(id) exceeds 36 bits")
        }
    }

    func testMarkersAreDistinct() {
        // The dictionary's whole purpose is unambiguous ids, so a duplicate here
        // means the table was truncated or misaligned during extraction.
        var seen = Set<UInt64>()
        for id in 0..<ArucoDictionary.count {
            guard let bits = ArucoDictionary.bits(forId: id) else { continue }
            XCTAssertTrue(seen.insert(bits).inserted, "id \(id) duplicates an earlier marker")
        }
    }
}
