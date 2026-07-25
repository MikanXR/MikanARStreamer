import CoreMedia
import Foundation
import VideoToolbox

/// Output from the H.264 encoder, carrying one access unit (frame).
///
/// > Note: `CMSampleBuffer` is not `Sendable`. This struct is marked
/// > `@unchecked Sendable` because the sample buffer is produced and consumed
/// > exclusively on the encoder's internal serial queue.
public struct EncodedFrame: @unchecked Sendable {
    /// The `frameSeq` from the originating AR frame (passed through via refcon).
    public let frameSeq: UInt32
    /// Capture timestamp in microseconds.
    public let captureTimestampUs: UInt64
    /// Encoded sample buffer containing AVCC NAL units.
    public let sampleBuffer: CMSampleBuffer
    /// `true` if this is a keyframe (IDR).
    public let isKeyFrame: Bool
}

/// Top-level C function for the VTCompressionSession output callback.
/// Cannot capture Swift context, so uses the session-level refcon.
private func h264EncoderOutputCallback(
    _ refcon: UnsafeMutableRawPointer?,
    _ sourceFrameRefcon: UnsafeMutableRawPointer?,
    _ status: OSStatus,
    _ flags: VTEncodeInfoFlags,
    _ sampleBuffer: CMSampleBuffer?
) {
    guard let refcon else { return }
    let encoder: H264Encoder = Unmanaged.fromOpaque(refcon).takeUnretainedValue()
    encoder.outputCallback(
        sourceFrameRefcon: sourceFrameRefcon,
        status: status,
        flags: flags,
        sampleBuffer: sampleBuffer
    )
}

/// Wraps `VTCompressionSession` to H.264-encode ARKit color frames.
///
/// All mutable session state is confined to a dedicated serial ``DispatchQueue``
/// so the encoder is safe to call from ARKit's capture thread.
///
/// - ``encode(frame:)`` is the fast-path entry point called from the capture
///   thread. It queues work onto the encoder's internal queue and returns
///   immediately.
/// - Encoded output is delivered asynchronously via ``onEncodedFrame``, called
///   on the encoder's internal queue.
public final class H264Encoder: @unchecked Sendable {
    // MARK: - Public API

    /// Closure invoked for each encoded access unit.
    /// Called on the encoder's internal serial queue.
    public var onEncodedFrame: (EncodedFrame) -> Void = { _ in }

    /// Encode a captured frame. Call from ARKit's capture thread; returns immediately.
    func encode(frame: CapturedFrame) {
        _queue.async { [weak self] in
            self?.doEncode(frame: frame)
        }
    }

    /// Flush any in-flight frames and deliver their output. Call before ``stop()``.
    public func flush() {
        _queue.sync { [weak self] in
            self?.doFlush()
        }
    }

    /// Tear down the compression session. Idempotent.
    public func stop() {
        _queue.async { [weak self] in
            self?.doStop()
        }
    }

    // MARK: - Internal state

    private let _queue: DispatchQueue
    private var _session: VTCompressionSession?
    private var _width: Int32 = 0
    private var _height: Int32 = 0
    // Last bitrate/fps passed to start(), kept so doEncode() can recreate the
    // session with the same settings if the source dimensions change mid-stream.
    private var _bitrate: Int = 0
    private var _fps: Int = 30

    // MARK: - Init

    public init() {
        self._queue = DispatchQueue(
            label: "com.mikan.ARStreamer.H264Encoder",
            target: .global(qos: .userInitiated)
        )
    }

    // MARK: - Session lifecycle

    func start(width: Int, height: Int, bitrate: Int, fps: Int) {
        doStop()

        guard width > 0, height > 0 else {
            print("[H264Encoder] Refusing to create session with zero dimensions")
            return
        }

        _bitrate = bitrate
        _fps = fps

        let refcon = Unmanaged.passUnretained(self).toOpaque()

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: kCFAllocatorDefault,
            outputCallback: h264EncoderOutputCallback,
            refcon: refcon,
            compressionSessionOut: &session
        )

        guard status == noErr, let s = session else {
            print("[H264Encoder] VTCompressionSessionCreate failed: \(status)")
            return
        }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering,
                             value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: bitrate as CFNumber)
        // DataRateLimits takes (bytes, seconds) pairs - "no more than N bytes may be
        // produced in any given window of that many seconds" - NOT bits/sec like
        // AverageBitRate. Allow up to 2x the average bitrate (converted to bytes)
        // over a 1-second window, to give the rate controller headroom for busy frames.
        let bytesPerSecondCap = (bitrate * 2) / 8
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [bytesPerSecondCap, 1] as CFArray)

        let keyframeInterval = max(fps, 1)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: keyframeInterval as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: keyframeInterval * 1_000_000 / fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: fps as CFNumber)

        VTCompressionSessionPrepareToEncodeFrames(s)

        _session = s
        _width = Int32(width)
        _height = Int32(height)

        print("[H264Encoder] Session created: \(width)x\(height) @ \(bitrate)bps, keyframe every \(keyframeInterval)f")
    }

    // MARK: - Encode

    private func doEncode(frame: CapturedFrame) {
        guard _session != nil else {
            print("[H264Encoder] No session — dropping frame \(frame.frameSeq)")
            return
        }

        let newWidth = Int32(CVPixelBufferGetWidth(frame.colorPixelBuffer))
        let newHeight = Int32(CVPixelBufferGetHeight(frame.colorPixelBuffer))

        if newWidth != _width || newHeight != _height {
            print("[H264Encoder] Dimension change (\(_width)x\(_height) → \(newWidth)x\(newHeight)) — recreating session")
            // Reuses the bitrate/fps from the last start() call. Runs on _queue (same
            // queue doEncode/doStop/outputCallback already use), so this doesn't need
            // any extra synchronization beyond what start()/doStop() already do.
            start(width: Int(newWidth), height: Int(newHeight), bitrate: _bitrate, fps: _fps)
        }

        guard let session = _session else {
            print("[H264Encoder] Session (re)creation failed — dropping frame \(frame.frameSeq)")
            return
        }

        let presentationTime = CMTimeMake(
            value: Int64(frame.captureTimestampUs),
            timescale: 1_000_000
        )

        // Encode frameSeq into the refcon pointer. We store `frameSeq + 1` because
        // `UnsafeMutableRawPointer(bitPattern:)` returns nil for a bit pattern of 0,
        // which would make a legitimate frameSeq of 0 (it recurs on every UInt32 wrap)
        // indistinguishable from "no refcon" and cause that frame to be dropped in the
        // output callback. The callback subtracts 1 to recover the original value.
        let refcon = UnsafeMutableRawPointer(bitPattern: UInt(frame.frameSeq) + 1)

        var infoFlags: VTEncodeInfoFlags = []

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: frame.colorPixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime.invalid,
            frameProperties: nil,
            sourceFrameRefcon: refcon,
            infoFlagsOut: &infoFlags
        )
    }

    // MARK: - Output callback

    /// Called on _queue when the encoder produces output.
    func outputCallback(
        sourceFrameRefcon: UnsafeMutableRawPointer?,
        status: OSStatus,
        flags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?
    ) {
        guard status == noErr, let sampleBuffer else { return }

        guard let sourceFrameRefcon else { return }
        // Recover frameSeq: doEncode stored `frameSeq + 1` (see note there).
        let seq = UInt(bitPattern: sourceFrameRefcon)
        let seq32 = UInt32(seq - 1)

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        let isKeyFrame: Bool
        if let attachments = attachments as? [[AnyHashable: Any]], !attachments.isEmpty {
            let firstAttachment = attachments[0]
            if let notSync = firstAttachment[kCMSampleAttachmentKey_NotSync as String] as? Bool {
                isKeyFrame = !notSync
            } else {
                isKeyFrame = true
            }
        } else {
            isKeyFrame = true
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestampUs = UInt64(CMTimeGetSeconds(pts) * 1_000_000)

        let encoded = EncodedFrame(
            frameSeq: seq32,
            captureTimestampUs: timestampUs,
            sampleBuffer: sampleBuffer,
            isKeyFrame: isKeyFrame
        )

        onEncodedFrame(encoded)
    }

    // MARK: - Flush / Stop

    private func doFlush() {
        guard let session = _session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: CMTime.invalid)
    }

    private func doStop() {
        guard let session = _session else { return }

        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: CMTime.invalid)
        VTCompressionSessionInvalidate(session)

        _session = nil
        _width = 0
        _height = 0

        print("[H264Encoder] Session closed")
    }
}
