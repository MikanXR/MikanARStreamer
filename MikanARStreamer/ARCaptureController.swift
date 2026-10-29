import ARKit
import AVFoundation
import Foundation
import os
import simd

/// A single captured AR frame, ready for downstream consumption.
///
/// > Note: `CVPixelBuffer` is not `Sendable`, and it is the only field here that
/// > isn't. This struct is marked `@unchecked Sendable` because a frame is built at
/// > exactly one site (``ARCaptureController``'s capture delegate) and then travels
/// > a strictly linear handoff - ARKit's delegate thread, to `_frameQueue`, to the
/// > encoder's queue, to VideoToolbox - so it is never read from two threads at
/// > once. The buffer is CF-retained for the life of the struct, so ARKit cannot
/// > recycle it underneath a frame still in flight. Holding a frame past that
/// > handoff, or fanning one out to several consumers, breaks this and the compiler
/// > will not warn you.
struct CapturedFrame: @unchecked Sendable {
    /// Monotonically increasing sequence number (wraps at UInt32.max).
    let frameSeq: UInt32
    /// Capture timestamp in microseconds, derived from ARKit's monotonic clock.
    let captureTimestampUs: UInt64
    /// Color (RGB) pixel buffer from the AR frame.
    let colorPixelBuffer: CVPixelBuffer
    /// World-to-camera transform (camera pose in world space).
    let transform: simd_float4x4
    /// Color camera intrinsics matrix.
    let intrinsics: simd_float3x3
    /// Resolution of the color capture.
    let imageResolution: CGSize
    /// The frame's LiDAR depth, copied out of ARKit's buffers, when the
    /// session was asked for scene depth and the sensor delivered one.
    var depth: DepthFrame? = nil
}

/// Coarse camera-authorization outcome relevant to starting capture.
enum CameraAuthorization {
    case authorized
    case denied        // includes `.restricted` — user cannot grant access here
    case notDetermined // access has not yet been requested
}

/// Controls ARSession capture with frame-rate throttling.
final class ARCaptureController: NSObject, ARSessionDelegate, @unchecked Sendable {
    // MARK: - Camera permission

    /// Current camera authorization status. ARKit needs camera access; if this is
    /// `.denied` the session would silently fail, so callers should gate on it.
    static func cameraAuthorization() -> CameraAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    /// Request camera access (only meaningful when status is `.notDetermined`).
    /// The completion is always delivered on the main actor, which is what callers
    /// need: AVFoundation answers on an arbitrary thread, and the only caller is a
    /// SwiftUI view whose state is main-actor isolated.
    static func requestCameraAccess(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in completion(granted) }
        }
    }

    // MARK: - Public API

    /// Identifies the ARKit world origin every emitted pose is expressed in.
    /// One id per origin: the session is run without `.resetTracking`, so a
    /// pause and resume relocalizes into the same map and the id holds for the
    /// controller's lifetime. Anything that ever passes `.resetTracking` must
    /// mint a new one, or captures on either side of the reset will claim a
    /// shared frame they do not have.
    let sessionId = UUID().uuidString

    /// Closure invoked for each emitted (throttled) frame.
    /// Called on ARKit's internal capture thread — do not block.
    var onFrameCaptured: (CapturedFrame) -> Void = { _ in }

    /// Called with every frame's camera pose and whether tracking is limited,
    /// ahead of the frame-rate gate, so a watcher sees the camera as often as
    /// ARKit does. Called on ARKit's capture thread. Set from the main thread
    /// and read per frame, so it lives behind the lock.
    var onPoseObserved: (@Sendable (simd_float4x4, Bool) -> Void)? {
        get { stateLock.withLock { _onPoseObserved } }
        set { stateLock.withLock { _onPoseObserved = newValue } }
    }

    /// Called with a copy of a frame's depth, its pose, and its intrinsics
    /// scaled to the depth map, at most once per `depthObserveInterval`, ahead
    /// of the frame-rate gate, while the session carries scene depth and
    /// tracking is normal. A limited-tracking pose is skipped rather than
    /// trusted. Called on ARKit's capture thread, so the consumer hands off
    /// and returns. The live fusion is the consumer; nil stops it.
    var onDepthObserved: (@Sendable (DepthObservation) -> Void)? {
        get { stateLock.withLock { _onDepthObserved } }
        set { stateLock.withLock { _onDepthObserved = newValue } }
    }

    /// Seconds between depth observations
    var depthObserveInterval: Double {
        get { stateLock.withLock { _depthObserveInterval } }
        set { stateLock.withLock { _depthObserveInterval = max(newValue, 0.01) } }
    }

    /// Target frames-per-second for emission throttling.
    /// Changes take effect immediately without restarting the session.
    var targetFPS: Double {
        get { stateLock.withLock { _targetFPS } }
        set {
            // Applied synchronously. Callers set this immediately before start(),
            // and start() reads it during configuration() to choose the capture
            // format - so deferring the write to a later main-queue turn meant
            // that read saw the *previous* value. The format then never matched
            // the requested rate: 60fps silently capped at 30 because a 30fps
            // format was pinned, and 15fps still ran the camera at 30 and threw
            // half the frames away, which is the waste selectVideoFormat exists
            // to avoid. The lock makes this safe to set from any thread, so the
            // hop bought nothing.
            let safeFPS = max(newValue, 1.0)
            stateLock.withLock {
                _targetFPS = safeFPS
                emitInterval = 1.0 / safeFPS
            }
        }
    }

    /// Ask the session for LiDAR scene depth and copy it into each emitted
    /// frame. Takes effect on the next `start()`, which re-runs the
    /// configuration. Raw `.sceneDepth` rather than the smoothed variant,
    /// because smoothing blends across time and lags a moving camera, and a
    /// fused mesh wants each frame to describe its own instant. Autofocus is
    /// held off in every session, which also keeps the recorded intrinsics
    /// stable across the take.
    var sceneDepthEnabled: Bool {
        get { stateLock.withLock { _sceneDepthEnabled } }
        set { stateLock.withLock { _sceneDepthEnabled = newValue } }
    }

    /// Whether frames will actually carry depth: enabled, and the device has
    /// the sensor.
    var isSceneDepthActive: Bool {
        sceneDepthEnabled && Self.supportsSceneDepth
    }

    static var supportsSceneDepth: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    /// Current camera tracking state (for downstream diagnostics).
    var trackingState: ARCamera.TrackingState {
        _session.currentFrame?.camera.trackingState ?? .notAvailable
    }

    /// Pixel dimensions of the camera image, in the sensor's own landscape
    /// orientation. Read from the format rather than from `currentFrame`, so a
    /// view can size itself to the feed's shape before the first frame lands
    /// instead of starting at the wrong aspect and snapping.
    ///
    /// `selectVideoFormat` only ever varies the frame rate, so this does not
    /// change with the configured fps, but it does vary by device.
    var imageResolution: CGSize {
        Self.selectVideoFormat(targetFPS: targetFPS)?.imageResolution
            ?? ARWorldTrackingConfiguration.supportedVideoFormats.first?.imageResolution
            ?? CGSize(width: 4, height: 3)
    }

    // MARK: - Internal state

    private let _session = ARSession()
    private var _targetFPS: Double = 30
    private var emitInterval: Double = 1.0 / 30
    private var _sceneDepthEnabled = false
    private var _onPoseObserved: (@Sendable (simd_float4x4, Bool) -> Void)?
    private var _onDepthObserved: (@Sendable (DepthObservation) -> Void)?
    private var _depthObserveInterval: Double = 0.1
    // OSAllocatedUnfairLock rather than a bare os_unfair_lock stored property:
    // os_unfair_lock_lock(&property) relies on inout-to-pointer conversion, which
    // is not guaranteed to yield the property's own address, so the lock taken can
    // be a temporary copy that serializes nothing.
    private let stateLock = OSAllocatedUnfairLock()

    private var lastEmitTime: CFAbsoluteTime = 0
    /// ARKit's thread only, like `lastEmitTime`
    private var lastDepthObserveTime: CFAbsoluteTime = 0
    private var frameSeq: UInt32 = 0

    // MARK: - Init / Lifecycle

    override init() {
        super.init()
        _session.delegate = self
    }

    /// Start the AR session. Call once, typically from the view lifecycle.
    func start() {
        _session.run(configuration(), options: [])
    }

    /// Stop the AR session (pauses capture, resets throttling state).
    func stop() {
        _session.pause()
        lastEmitTime = 0
    }

    /// Return the underlying session (for overlay views, etc.).
    func session() -> ARSession {
        _session
    }

    // MARK: - ARSessionDelegate

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // --- Frame-rate gate ---
        let now = CACurrentMediaTime()
        let elapsed = now - lastEmitTime

        let (interval, wantsDepth, poseObserver, depthObserver, depthInterval) = stateLock.withLock {
            (emitInterval, _sceneDepthEnabled, _onPoseObserved, _onDepthObserved, _depthObserveInterval)
        }

        if let poseObserver {
            let limited: Bool
            if case .normal = frame.camera.trackingState {
                limited = false
            } else {
                limited = true
            }
            poseObserver(frame.camera.transform, limited)
        }

        // The same jitter tolerance as the emit gate below, so a 10 Hz
        // observer on a 30 fps camera takes every third frame rather than
        // every fourth
        if let depthObserver, now - lastDepthObserveTime >= depthInterval * 0.85,
           case .normal = frame.camera.trackingState,
           let sceneDepth = frame.sceneDepth, let confidenceMap = sceneDepth.confidenceMap,
           let depth = DepthFrame(depthMap: sceneDepth.depthMap, confidenceMap: confidenceMap) {
            lastDepthObserveTime = now
            depthObserver(DepthObservation(
                depth: depth,
                cameraToWorld: frame.camera.transform,
                colorIntrinsics: frame.camera.intrinsics,
                imageWidth: Float(frame.camera.imageResolution.width),
                imageHeight: Float(frame.camera.imageResolution.height)))
        }

        // ARKit delivers on the capture format's own cadence, and selectVideoFormat
        // already pins the slowest format that meets the target - so the delivery
        // rate and the emit rate are usually the same. Demanding that a *full*
        // interval have elapsed then discards a frame every time delivery jitters
        // fractionally early, and the next one only arrives a whole period later.
        // That halves the effective rate and reads downstream as a stutter:
        // measured 18.3fps against a 30fps target, with 57% of frames a double
        // period apart. The tolerance keeps the throttle useful when the format
        // really is faster than the target, without eating frames when it is not.
        let jitterTolerance = interval * 0.15
        guard elapsed >= interval - jitterTolerance else { return }

        lastEmitTime = now

        // --- Increment sequence (wraps naturally at UInt32.max) ---
        frameSeq &+= 1
        let seq = frameSeq

        // --- Timestamp in microseconds ---
        let timestampUs = UInt64(frame.timestamp * 1_000_000)

        // Copied here, on ARKit's thread, so the ARFrame and its depth buffers
        // are released as soon as this callback returns. Only the colour
        // buffer travels on as a reference.
        var depth: DepthFrame?
        if wantsDepth, let sceneDepth = frame.sceneDepth, let confidenceMap = sceneDepth.confidenceMap {
            depth = DepthFrame(depthMap: sceneDepth.depthMap, confidenceMap: confidenceMap)
        }

        // Raw ARKit world pose, deliberately unmodified. MikanXR solves the
        // offset into its own stage space at its end (Align Camera), so this app
        // never needs to know that space exists.
        let captured = CapturedFrame(
            frameSeq: seq,
            captureTimestampUs: timestampUs,
            colorPixelBuffer: frame.capturedImage,
            transform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            imageResolution: frame.camera.imageResolution,
            depth: depth
        )

        onFrameCaptured(captured)
    }

    // MARK: - Private

    private func configuration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        let (targetFPS, wantsDepth) = stateLock.withLock { (_targetFPS, _sceneDepthEnabled) }

        // A fixed focus in every session: MikanXR models the lens with one focus distance
        // relative to the camera, so a lens that refocused as the phone moved would leave
        // the editor's depth of field disagreeing with the video's own blur.
        config.isAutoFocusEnabled = false

        if wantsDepth, Self.supportsSceneDepth {
            config.frameSemantics = [.sceneDepth]
        }

        // ARKit runs the camera at the capture format's frame rate, regardless of our
        // emission throttle. The default format is typically 60 fps, so at a 30 fps
        // (or lower) target ARKit does roughly twice the work it needs to. Pin the
        // lowest-frame-rate format at the default resolution that still keeps up with
        // the target, cutting that wasted compute at the source (this is the load
        // behind ARKit's "resource constraints" warning).
        if let videoFormat = Self.selectVideoFormat(targetFPS: targetFPS) {
            config.videoFormat = videoFormat
            DebugLog.info(
                "ARCaptureController",
                "Video format: \(Int(videoFormat.imageResolution.width))x\(Int(videoFormat.imageResolution.height)) "
                    + "@ \(videoFormat.framesPerSecond)fps (emit target \(String(format: "%.0f", targetFPS))fps)"
                    + (config.frameSemantics.contains(.sceneDepth) ? ", scene depth on" : ""))
        }
        return config
    }

    /// Choose an `ARVideoFormat` that keeps the default capture resolution but runs at
    /// the lowest supported frame rate ≥ `targetFPS`. Keeping the resolution identical
    /// leaves the color/encoder path unchanged while reducing ARKit's per-frame compute.
    /// Returns nil when no formats are reported, leaving ARKit's default in place.
    private static func selectVideoFormat(targetFPS: Double) -> ARConfiguration.VideoFormat? {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        // `supportedVideoFormats.first` is the format ARKit would otherwise use.
        guard let defaultFormat = formats.first else { return nil }
        let resolution = defaultFormat.imageResolution
        let sameResolution = formats.filter { $0.imageResolution == resolution }
        // Prefer the slowest format that still keeps up with the emit rate; if the
        // target exceeds every available rate, fall back to the fastest we have.
        let meetsTarget = sameResolution.filter { Double($0.framesPerSecond) >= targetFPS }
        return meetsTarget.min(by: { $0.framesPerSecond < $1.framesPerSecond })
            ?? sameResolution.max(by: { $0.framesPerSecond < $1.framesPerSecond })
            ?? defaultFormat
    }
}
