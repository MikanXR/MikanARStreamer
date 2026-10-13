import XCTest
import CoreVideo

final class DepthTrackTests: XCTestCase {

    // MARK: - Helpers

    /// A pixel buffer padded to a wide row alignment, so a reader that ignores
    /// bytesPerRow lands on the wrong pixels.
    private func makeBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferBytesPerRowAlignmentKey: 256]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attributes as CFDictionary, &buffer)
        let result = try XCTUnwrap(buffer, "CVPixelBufferCreate failed: \(status)")
        XCTAssertGreaterThan(CVPixelBufferGetBytesPerRow(result), width * (format == kCVPixelFormatType_DepthFloat32 ? 4 : 1),
                             "the buffer should be padded for this test to mean anything")
        return result
    }

    private func fill<T>(_ buffer: CVPixelBuffer, as type: T.Type, _ value: (Int, Int) -> T) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)!
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            let rowPtr = base.advanced(by: row * stride).assumingMemoryBound(to: T.self)
            for col in 0..<CVPixelBufferGetWidth(buffer) {
                rowPtr[col] = value(row, col)
            }
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DepthTrackTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.size] as? NSNumber).intValue
    }

    private static func frame(width: Int, height: Int, depth: UInt16, confidence: UInt8) -> DepthFrame {
        DepthFrame(
            width: width,
            height: height,
            depthMillimetres: [UInt16](repeating: depth, count: width * height),
            confidence: [UInt8](repeating: confidence, count: width * height))
    }

    // MARK: - Unit conversion

    func testMillimetresFromMetres() {
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 1.2345), 1235)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 0.0004), 0, "below half a millimetre is invalid, not 1")
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 0.0005), 1)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 0), 0)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: -1), 0)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: .nan), 0)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: .infinity), 0)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 65.535), 65535)
        XCTAssertEqual(DepthFrame.millimetres(fromMetres: 65.536), 0, "past the uint16 range is invalid")
    }

    // MARK: - Pixel buffer copy

    func testCopiesPaddedBuffersRowByRow() throws {
        let width = 7, height = 3
        let depthMap = try makeBuffer(width: width, height: height, format: kCVPixelFormatType_DepthFloat32)
        let confidenceMap = try makeBuffer(width: width, height: height, format: kCVPixelFormatType_OneComponent8)
        fill(depthMap, as: Float.self) { row, col in Float(row * 10 + col) / 1000 }
        fill(confidenceMap, as: UInt8.self) { row, col in UInt8((row + col) % 3) }

        let frame = try XCTUnwrap(DepthFrame(depthMap: depthMap, confidenceMap: confidenceMap))
        XCTAssertEqual(frame.width, width)
        XCTAssertEqual(frame.height, height)
        XCTAssertEqual(frame.depthMillimetres.count, width * height)
        XCTAssertEqual(frame.confidence.count, width * height)
        for row in 0..<height {
            for col in 0..<width {
                XCTAssertEqual(frame.depthMillimetres[row * width + col], UInt16(row * 10 + col), "row \(row) col \(col)")
                XCTAssertEqual(frame.confidence[row * width + col], UInt8((row + col) % 3), "row \(row) col \(col)")
            }
        }
    }

    func testRejectsWrongFormatsAndMismatchedSizes() throws {
        let depthMap = try makeBuffer(width: 4, height: 2, format: kCVPixelFormatType_DepthFloat32)
        let confidenceMap = try makeBuffer(width: 4, height: 2, format: kCVPixelFormatType_OneComponent8)
        XCTAssertNotNil(DepthFrame(depthMap: depthMap, confidenceMap: confidenceMap))

        let bgra = try makeBuffer(width: 4, height: 2, format: kCVPixelFormatType_32BGRA)
        XCTAssertNil(DepthFrame(depthMap: bgra, confidenceMap: confidenceMap))
        XCTAssertNil(DepthFrame(depthMap: depthMap, confidenceMap: bgra))

        let smaller = try makeBuffer(width: 3, height: 2, format: kCVPixelFormatType_OneComponent8)
        XCTAssertNil(DepthFrame(depthMap: depthMap, confidenceMap: smaller))
    }

    // MARK: - Sidecar paths

    func testSidecarURLs() {
        let movie = URL(fileURLWithPath: "/tmp/Documents/take.mp4")
        XCTAssertEqual(DepthTrack.depthSidecarURL(for: movie).path, "/tmp/Documents/take.depth.bin")
        XCTAssertEqual(DepthTrack.confidenceSidecarURL(for: movie).path, "/tmp/Documents/take.conf.bin")
    }

    // MARK: - Writer

    func testWriterBackfillsFramesBeforeTheFirstDepthFrame() throws {
        let directory = try makeTemporaryDirectory()
        let depthURL = directory.appendingPathComponent("take.depth.bin")
        let confidenceURL = directory.appendingPathComponent("take.conf.bin")
        let writer = DepthTrackWriter(depthURL: depthURL, confidenceURL: confidenceURL)

        // Two movie frames pass before the sensor delivers.
        try writer.append(nil)
        try writer.append(nil)
        XCTAssertFalse(writer.isOpen)
        XCTAssertFalse(FileManager.default.fileExists(atPath: depthURL.path))

        try writer.append(Self.frame(width: 4, height: 2, depth: 1234, confidence: 2))
        XCTAssertTrue(writer.isOpen)
        try writer.append(nil)
        try writer.append(Self.frame(width: 4, height: 2, depth: 7, confidence: 1))

        let summary = try XCTUnwrap(try writer.finish())
        XCTAssertEqual(summary.width, 4)
        XCTAssertEqual(summary.height, 2)
        XCTAssertEqual(summary.framesWritten, 2)
        XCTAssertEqual(summary.framesMissing, 3)
        XCTAssertEqual(writer.recordCount, 5)

        // Five records of 4x2: the two backfilled zero records, a real one, a
        // zero record, a real one.
        let recordPixels = 8
        XCTAssertEqual(try fileSize(depthURL), 5 * recordPixels * 2)
        XCTAssertEqual(try fileSize(confidenceURL), 5 * recordPixels)

        let depthData = try Data(contentsOf: depthURL)
        let depths: [UInt16] = depthData.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        XCTAssertEqual(Array(depths[0..<16]), [UInt16](repeating: 0, count: 16))
        XCTAssertEqual(Array(depths[16..<24]), [UInt16](repeating: 1234, count: 8))
        XCTAssertEqual(Array(depths[24..<32]), [UInt16](repeating: 0, count: 8))
        XCTAssertEqual(Array(depths[32..<40]), [UInt16](repeating: 7, count: 8))

        let confidence = [UInt8](try Data(contentsOf: confidenceURL))
        XCTAssertEqual(Array(confidence[16..<24]), [UInt8](repeating: 2, count: 8))
        XCTAssertEqual(Array(confidence[32..<40]), [UInt8](repeating: 1, count: 8))
    }

    func testWriterWithNoDepthFramesWritesNothing() throws {
        let directory = try makeTemporaryDirectory()
        let depthURL = directory.appendingPathComponent("take.depth.bin")
        let confidenceURL = directory.appendingPathComponent("take.conf.bin")
        let writer = DepthTrackWriter(depthURL: depthURL, confidenceURL: confidenceURL)

        try writer.append(nil)
        try writer.append(nil)
        XCTAssertNil(try writer.finish())
        XCTAssertFalse(FileManager.default.fileExists(atPath: depthURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: confidenceURL.path))
    }

    func testWriterRecordsASizeMismatchAsMissing() throws {
        let directory = try makeTemporaryDirectory()
        let writer = DepthTrackWriter(
            depthURL: directory.appendingPathComponent("take.depth.bin"),
            confidenceURL: directory.appendingPathComponent("take.conf.bin"))

        try writer.append(Self.frame(width: 4, height: 2, depth: 1, confidence: 2))
        XCTAssertThrowsError(try writer.append(Self.frame(width: 2, height: 2, depth: 1, confidence: 2)))

        let summary = try XCTUnwrap(try writer.finish())
        XCTAssertEqual(summary.framesWritten, 1)
        XCTAssertEqual(summary.framesMissing, 1)
        XCTAssertEqual(try fileSize(summary.depthURL), 2 * 8 * 2, "the mismatched frame still occupies a record")
    }

    func testCancelDeletesTheFiles() throws {
        let directory = try makeTemporaryDirectory()
        let depthURL = directory.appendingPathComponent("take.depth.bin")
        let confidenceURL = directory.appendingPathComponent("take.conf.bin")
        let writer = DepthTrackWriter(depthURL: depthURL, confidenceURL: confidenceURL)

        try writer.append(Self.frame(width: 4, height: 2, depth: 1, confidence: 2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: depthURL.path))
        writer.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: depthURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: confidenceURL.path))
    }
}
