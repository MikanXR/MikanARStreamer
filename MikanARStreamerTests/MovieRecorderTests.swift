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
