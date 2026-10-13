import XCTest
import AVFoundation
import CoreVideo
import simd

final class MovieRecorderTests: XCTestCase, @unchecked Sendable {

    // MARK: - Helpers

    /// Create a synthetic BGRA pixel buffer, filled with one color.
    private func makePixelBuffer(width: Int, height: Int, color: UInt32) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        let buffer = try XCTUnwrap(pixelBuffer, "CVPixelBufferCreate failed: \(status)")

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let baseAddress = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = baseAddress.bindMemory(to: UInt32.self, capacity: bytesPerRow / 4)
        for row in 0..<height {
            let rowPtr = ptr.advanced(by: row * bytesPerRow / 4)
            for col in 0..<width {
                rowPtr[col] = color
            }
        }
        return buffer
    }

    /// Whether an error is the simulator telling us it has no H.264 encoder to
    /// offer, as opposed to a bug in the recorder. VideoToolbox reports the
    /// former as kVTCouldNotFindVideoEncoderErr (-12908) or
    /// kVTVideoEncoderNotAvailableNowErr (-12915), usually wrapped in an
    /// AVFoundation error, so the underlying chain is walked.
    private static func isEncoderAvailabilityError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let e = current {
            if e.domain == NSOSStatusErrorDomain, [-12908, -12915, -12903].contains(e.code) {
                return true
            }
            if e.localizedDescription.localizedCaseInsensitiveContains("encoder") {
                return true
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Box for carrying the recorder's result across the expectation wait.
    /// Unchecked because the expectation orders the one write before the read.
    private final class ResultBox: @unchecked Sendable {
        var value: Result<MovieRecordingResult, Error>?
    }

    // MARK: - Tests

    func testStartAppendFinishWritesMovieAndPoseTrack() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovieRecorderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movieURL = directory.appendingPathComponent("take.mp4")

        let recorder = MovieRecorder()
        XCTAssertFalse(recorder.isRecording)

        do {
            try recorder.start(url: movieURL, width: 64, height: 48, fps: 30, bitrate: 500_000, sessionId: "test-session")
        } catch {
            #if targetEnvironment(simulator)
            if Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            throw error
        }
        XCTAssertTrue(recorder.isRecording)

        let frameInterval: UInt64 = 33_333
        let firstTimestamp: UInt64 = 10_000_000
        for i in 0..<10 {
            let seq = UInt32(i)
            let frame = CapturedFrame(
                frameSeq: seq,
                captureTimestampUs: firstTimestamp + UInt64(i) * frameInterval,
                colorPixelBuffer: try makePixelBuffer(width: 64, height: 48, color: 0xFF0000FF),
                transform: simd_float4x4(1),
                intrinsics: simd_float3x3(1),
                imageResolution: CGSize(width: 64, height: 48)
            )
            recorder.append(frame)
        }

        let finished = expectation(description: "recording finished")
        let box = ResultBox()
        recorder.finish { result in
            box.value = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: 15)

        let result: MovieRecordingResult
        switch try XCTUnwrap(box.value) {
        case .success(let value):
            result = value
        case .failure(let error):
            #if targetEnvironment(simulator)
            if Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            XCTFail("finish failed: \(error)")
            return
        }

        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(result.movieURL, movieURL)
        XCTAssertEqual(result.poseTrackURL, PoseTrack.sidecarURL(for: movieURL))
        XCTAssertGreaterThan(result.framesWritten, 0)
        XCTAssertEqual(result.framesWritten + result.framesDropped, 10)

        let movieAttributes = try FileManager.default.attributesOfItem(atPath: movieURL.path)
        let movieBytes = try XCTUnwrap(movieAttributes[.size] as? NSNumber).intValue
        XCTAssertGreaterThan(movieBytes, 0)

        let track = try JSONDecoder().decode(PoseTrack.self, from: Data(contentsOf: result.poseTrackURL))
        XCTAssertEqual(track.sessionId, "test-session")
        XCTAssertEqual(track.imageWidth, 64)
        XCTAssertEqual(track.imageHeight, 48)
        XCTAssertEqual(track.frames.count, result.framesWritten)
        XCTAssertEqual(track.firstCaptureTimestampUs, firstTimestamp)
        XCTAssertEqual(track.frames[0].timeUs, 0)
        if track.frames.count > 1 {
            XCTAssertEqual(track.frames[1].timeUs, frameInterval)
        }
        if result.framesWritten == 10 {
            XCTAssertEqual(result.duration, Double(9 * frameInterval) / 1_000_000, accuracy: 0.000_001)
        }
    }

    /// With depth asked for, every written movie frame gets one record in each
    /// sidecar, a frame without depth gets a zero record, and the pose track
    /// declares the record size.
    func testRecordsDepthSidecarsInLockstep() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovieRecorderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movieURL = directory.appendingPathComponent("take.mp4")

        let recorder = MovieRecorder()
        do {
            try recorder.start(url: movieURL, width: 64, height: 48, fps: 30, bitrate: 500_000,
                               sessionId: "test-session", recordDepth: true)
        } catch {
            #if targetEnvironment(simulator)
            if Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            throw error
        }

        let depthWidth = 8, depthHeight = 6
        for i in 0..<6 {
            // The third frame has no depth, as a frame before the sensor warms up would not.
            let depth: DepthFrame? = i == 2 ? nil : DepthFrame(
                width: depthWidth,
                height: depthHeight,
                depthMillimetres: [UInt16](repeating: UInt16(100 + i), count: depthWidth * depthHeight),
                confidence: [UInt8](repeating: 2, count: depthWidth * depthHeight))
            recorder.append(CapturedFrame(
                frameSeq: UInt32(i),
                captureTimestampUs: 10_000_000 + UInt64(i) * 33_333,
                colorPixelBuffer: try makePixelBuffer(width: 64, height: 48, color: 0xFF00FF00),
                transform: simd_float4x4(1),
                intrinsics: simd_float3x3(1),
                imageResolution: CGSize(width: 64, height: 48),
                depth: depth
            ))
        }

        let finished = expectation(description: "recording finished")
        let box = ResultBox()
        recorder.finish { result in
            box.value = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: 15)

        let result: MovieRecordingResult
        switch try XCTUnwrap(box.value) {
        case .success(let value):
            result = value
        case .failure(let error):
            #if targetEnvironment(simulator)
            if Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            XCTFail("finish failed: \(error)")
            return
        }

        let depth = try XCTUnwrap(result.depthTrack)
        XCTAssertEqual(depth.depthURL, DepthTrack.depthSidecarURL(for: movieURL))
        XCTAssertEqual(depth.confidenceURL, DepthTrack.confidenceSidecarURL(for: movieURL))
        XCTAssertEqual(depth.width, depthWidth)
        XCTAssertEqual(depth.height, depthHeight)
        XCTAssertEqual(depth.framesWritten + depth.framesMissing, result.framesWritten)

        let recordPixels = depthWidth * depthHeight
        let depthBytes = try XCTUnwrap(
            try FileManager.default.attributesOfItem(atPath: depth.depthURL.path)[.size] as? NSNumber).intValue
        let confidenceBytes = try XCTUnwrap(
            try FileManager.default.attributesOfItem(atPath: depth.confidenceURL.path)[.size] as? NSNumber).intValue
        XCTAssertEqual(depthBytes, result.framesWritten * recordPixels * 2)
        XCTAssertEqual(confidenceBytes, result.framesWritten * recordPixels)

        let track = try JSONDecoder().decode(PoseTrack.self, from: Data(contentsOf: result.poseTrackURL))
        XCTAssertEqual(track.frames.count, result.framesWritten)
        XCTAssertEqual(track.depthWidth, depthWidth)
        XCTAssertEqual(track.depthHeight, depthHeight)
        XCTAssertEqual(track.depthUnitMm, 1)

        // Record i matches frame i: the dropped-depth frame reads as zeros.
        if result.framesWritten == 6, depth.framesMissing == 1 {
            let data = try Data(contentsOf: depth.depthURL)
            let values: [UInt16] = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            XCTAssertEqual(values[0], 100)
            XCTAssertEqual(values[1 * recordPixels], 101)
            XCTAssertEqual(values[2 * recordPixels], 0)
            XCTAssertEqual(values[3 * recordPixels], 103)
        }
    }

    /// Asking for depth on a take whose frames never carry any leaves no
    /// sidecar files and no depth header.
    func testNoDepthFramesLeavesNoSidecars() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovieRecorderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movieURL = directory.appendingPathComponent("take.mp4")

        let recorder = MovieRecorder()
        do {
            try recorder.start(url: movieURL, width: 64, height: 48, fps: 30, bitrate: 500_000,
                               sessionId: "test-session", recordDepth: true)
        } catch {
            #if targetEnvironment(simulator)
            if Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            throw error
        }
        for i in 0..<3 {
            recorder.append(CapturedFrame(
                frameSeq: UInt32(i),
                captureTimestampUs: 10_000_000 + UInt64(i) * 33_333,
                colorPixelBuffer: try makePixelBuffer(width: 64, height: 48, color: 0xFF0000FF),
                transform: simd_float4x4(1),
                intrinsics: simd_float3x3(1),
                imageResolution: CGSize(width: 64, height: 48)
            ))
        }

        let finished = expectation(description: "recording finished")
        let box = ResultBox()
        recorder.finish { result in
            box.value = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: 15)

        guard case .success(let result) = try XCTUnwrap(box.value) else {
            #if targetEnvironment(simulator)
            if case .failure(let error) = box.value!, Self.isEncoderAvailabilityError(error) {
                throw XCTSkip("No H.264 encoder on the simulator: \(error)")
            }
            #endif
            XCTFail("finish failed")
            return
        }
        XCTAssertNil(result.depthTrack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DepthTrack.depthSidecarURL(for: movieURL).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: DepthTrack.confidenceSidecarURL(for: movieURL).path))
        let track = try JSONDecoder().decode(PoseTrack.self, from: Data(contentsOf: result.poseTrackURL))
        XCTAssertFalse(track.hasDepthTrack)
    }

    func testFinishWithoutStartFails() throws {
        let recorder = MovieRecorder()
        let finished = expectation(description: "finish reported")
        let box = ResultBox()
        recorder.finish { result in
            box.value = result
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)

        guard case .failure = try XCTUnwrap(box.value) else {
            XCTFail("finish without start should fail")
            return
        }
    }
}
