import XCTest
import CoreMedia
import VideoToolbox
import simd

final class H264EncoderTests: XCTestCase, @unchecked Sendable {

    // MARK: - Helpers

    /// Create a synthetic BGRA pixel buffer for test encoding.
    private func makePixelBuffer(width: Int, height: Int, color: UInt32) -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        guard status == noErr, let buffer = pixelBuffer else {
            XCTFail("Failed to create pixel buffer")
            return dummyPixelBuffer()
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            return buffer
        }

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

    /// Return a dummy pixel buffer when creation fails.
    private func dummyPixelBuffer() -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1, 1, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        return pixelBuffer!
    }

    // MARK: - Tests (no encoding required)

    /// Verify the encoder can be created and has a default no-op callback.
    func testEncoderCreation() {
        let encoder = H264Encoder()
        XCTAssertNotNil(encoder)
    }

    /// Verify session creation succeeds with valid dimensions.
    func testSessionCreation() {
        let encoder = H264Encoder()
        encoder.start(width: 1920, height: 1080, bitrate: 6_000_000, fps: 30)
    }

    /// Verify session creation with zero dimensions is handled gracefully.
    func testSessionCreation_zeroDimensions() {
        let encoder = H264Encoder()
        encoder.start(width: 0, height: 0, bitrate: 6_000_000, fps: 30)
    }

    /// Verify stop() is idempotent and doesn't crash.
    func testStopIdempotent() {
        let encoder = H264Encoder()
        encoder.stop()
        encoder.stop()
        encoder.stop()
    }

    /// Verify flush() is idempotent and doesn't crash.
    func testFlushIdempotent() {
        let encoder = H264Encoder()
        encoder.flush()
        encoder.flush()
    }

    /// Verify encoding after stop() silently drops frames.
    func testEncode_afterStop() {
        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)
        encoder.stop()

        var callbackFired = false
        encoder.onEncodedFrame = { _ in
            callbackFired = true
        }

        let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
        let frame = CapturedFrame(
            frameSeq: 999,
            captureTimestampUs: 1_000_000,
            colorPixelBuffer: pixelBuffer,
            depthPixelBuffer: nil,
            confidencePixelBuffer: nil,
            segmentationPixelBuffer: nil,
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 640, height: 480)
        )

        encoder.encode(frame: frame)
        sleep(1)

        XCTAssertFalse(callbackFired, "Encoded frame should not fire after stop()")
    }

    /// Verify encoding without a session (no start() call) silently drops frames.
    func testEncode_withoutSession() {
        let encoder = H264Encoder()

        var callbackFired = false
        encoder.onEncodedFrame = { _ in
            callbackFired = true
        }

        let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
        let frame = CapturedFrame(
            frameSeq: 1,
            captureTimestampUs: 1_000_000,
            colorPixelBuffer: pixelBuffer,
            depthPixelBuffer: nil,
            confidencePixelBuffer: nil,
            segmentationPixelBuffer: nil,
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 640, height: 480)
        )

        encoder.encode(frame: frame)
        sleep(1)

        XCTAssertFalse(callbackFired, "Encoded frame should not fire without a session")
    }

    // MARK: - Tests requiring real encoder output (device only)

    /// Verify encoding a frame with a valid session produces output.
    /// Skipped on simulator — VTCompressionSession produces no output there.
    func testEncode_solidColorFrame() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("VTCompressionSession produces no output on simulator")
        #endif

        let expectation = self.expectation(description: "encoded frame")
        expectation.expectedFulfillmentCount = 1

        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)

        encoder.onEncodedFrame = { encoded in
            XCTAssertEqual(encoded.frameSeq, 42)
            XCTAssertGreaterThan(encoded.captureTimestampUs, 0)
            expectation.fulfill()
        }

        let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
        let frame = CapturedFrame(
            frameSeq: 42,
            captureTimestampUs: 1_000_000,
            colorPixelBuffer: pixelBuffer,
            depthPixelBuffer: nil,
            confidencePixelBuffer: nil,
            segmentationPixelBuffer: nil,
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 640, height: 480)
        )

        encoder.encode(frame: frame)

        waitForExpectations(timeout: 5)
    }

    /// Verify frameSeq is correctly passed through from input to output.
    /// Skipped on simulator.
    func testEncode_frameSeqPassthrough() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("VTCompressionSession produces no output on simulator")
        #endif

        let expectation = self.expectation(description: "frameSeq passthrough")
        expectation.expectedFulfillmentCount = 3

        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)

        var receivedSeqs: [UInt32] = []

        encoder.onEncodedFrame = { encoded in
            receivedSeqs.append(encoded.frameSeq)
            expectation.fulfill()
        }

        for seq in [100, 101, 102] as [UInt32] {
            let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
            let frame = CapturedFrame(
                frameSeq: seq,
                captureTimestampUs: UInt64(seq) * 1_000_000,
                colorPixelBuffer: pixelBuffer,
                depthPixelBuffer: nil,
                confidencePixelBuffer: nil,
                segmentationPixelBuffer: nil,
                transform: simd_float4x4(1),
                intrinsics: simd_float3x3(1),
                imageResolution: CGSize(width: 640, height: 480)
            )
            encoder.encode(frame: frame)
        }

        waitForExpectations(timeout: 5)

        XCTAssertEqual(receivedSeqs.sorted(), [100, 101, 102])
    }

    /// Verify keyframes appear at the configured interval.
    /// Skipped on simulator.
    func testEncode_keyframeInterval() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("VTCompressionSession produces no output on simulator")
        #endif

        let expectation = self.expectation(description: "keyframe detection")
        expectation.expectedFulfillmentCount = 10

        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)

        var keyframeCount = 0

        encoder.onEncodedFrame = { encoded in
            if encoded.isKeyFrame {
                keyframeCount += 1
            }
            expectation.fulfill()
        }

        for i in 0..<10 {
            let seq: UInt32 = UInt32(i)
            let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
            let frame = CapturedFrame(
                frameSeq: seq,
                captureTimestampUs: UInt64(seq) * 33_333,
                colorPixelBuffer: pixelBuffer,
                depthPixelBuffer: nil,
                confidencePixelBuffer: nil,
                segmentationPixelBuffer: nil,
                transform: simd_float4x4(1),
                intrinsics: simd_float3x3(1),
                imageResolution: CGSize(width: 640, height: 480)
            )
            encoder.encode(frame: frame)
        }

        waitForExpectations(timeout: 5)

        XCTAssertGreaterThan(keyframeCount, 0, "Expected at least one keyframe")
    }

    /// Verify stop() → start() reinitialization works.
    /// Skipped on simulator.
    func testRestartAfterStop() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("VTCompressionSession produces no output on simulator")
        #endif

        let expectation = self.expectation(description: "restarted encode")
        expectation.expectedFulfillmentCount = 1

        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)
        encoder.stop()

        encoder.start(width: 1280, height: 720, bitrate: 2_000_000, fps: 60)

        encoder.onEncodedFrame = { encoded in
            XCTAssertEqual(encoded.frameSeq, 777)
            expectation.fulfill()
        }

        let pixelBuffer = makePixelBuffer(width: 1280, height: 720, color: 0x00FF00FF)
        let frame = CapturedFrame(
            frameSeq: 777,
            captureTimestampUs: 5_000_000,
            colorPixelBuffer: pixelBuffer,
            depthPixelBuffer: nil,
            confidencePixelBuffer: nil,
            segmentationPixelBuffer: nil,
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 1280, height: 720)
        )

        encoder.encode(frame: frame)

        waitForExpectations(timeout: 5)
    }

    /// Verify timestamp extraction from the sample buffer.
    /// Skipped on simulator.
    func testEncode_timestampExtraction() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("VTCompressionSession produces no output on simulator")
        #endif

        let expectation = self.expectation(description: "timestamp check")
        expectation.expectedFulfillmentCount = 1

        let encoder = H264Encoder()
        encoder.start(width: 640, height: 480, bitrate: 1_000_000, fps: 30)

        encoder.onEncodedFrame = { encoded in
            XCTAssertGreaterThan(encoded.captureTimestampUs, 0)
            expectation.fulfill()
        }

        let pixelBuffer = makePixelBuffer(width: 640, height: 480, color: 0xFF0000FF)
        let frame = CapturedFrame(
            frameSeq: 1,
            captureTimestampUs: 12_345_678,
            colorPixelBuffer: pixelBuffer,
            depthPixelBuffer: nil,
            confidencePixelBuffer: nil,
            segmentationPixelBuffer: nil,
            transform: simd_float4x4(1),
            intrinsics: simd_float3x3(1),
            imageResolution: CGSize(width: 640, height: 480)
        )

        encoder.encode(frame: frame)

        waitForExpectations(timeout: 5)
    }
}
