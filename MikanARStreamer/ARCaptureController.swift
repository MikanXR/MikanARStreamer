import ARKit
import AVFoundation
import Foundation
import os
import simd

/// A single captured AR frame, ready for downstream consumption.
struct CapturedFrame {
    /// Monotonically increasing sequence number (wraps at UInt32.max).
    let frameSeq: UInt32
    /// Capture timestamp in microseconds, derived from ARKit's monotonic clock.
    let captureTimestampUs: UInt64
    /// Color (RGB) pixel buffer from the AR frame.
    let colorPixelBuffer: CVPixelBuffer
    /// Depth pixel buffer (nil when sceneDepth is disabled or unavailable on this frame).
    let depthPixelBuffer: CVPixelBuffer?
    /// Scene depth confidence pixel buffer (nil when sceneDepth is disabled or unavailable).
    let confidencePixelBuffer: CVPixelBuffer?
    /// Person-segmentation matte pixel buffer (nil when personSegmentation is disabled or
    /// unavailable on this frame). Native resolution is device-dependent and larger than depth.
    let segmentationPixelBuffer: CVPixelBuffer?
    /// World-to-camera transform (camera pose in world space).
    let transform: simd_float4x4
    /// Color camera intrinsics matrix.
    let intrinsics: simd_float3x3
    /// Resolution of the color capture.
    let imageResolution: CGSize
}

/// Coarse camera-authorization outcome relevant to starting capture.
enum CameraAuthorization {
    case authorized
    case denied        // includes `.restricted` — user cannot grant access here
    case notDetermined // access has not yet been requested
}

/// Controls ARSession capture with frame-rate throttling and depth gating.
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
    /// The completion is always delivered on the main queue.
    static func requestCameraAccess(_ completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    // MARK: - Public API

    /// Closure invoked for each emitted (throttled) frame.
    /// Called on ARKit's internal capture thread — do not block.
    var onFrameCaptured: (CapturedFrame) -> Void = { _ in }

    /// Target frames-per-second for emission throttling.
    /// Changes take effect immediately without restarting the session.
    var targetFPS: Double {
        get { _targetFPS }
        set {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                self._targetFPS = newValue
                self.emitInterval = 1.0 / newValue
                os_unfair_lock_unlock(&self.stateLock)
            }
        }
    }

    /// When true, requests `.sceneDepth` in the AR configuration.
    /// When false, runs world-tracking-only (pose) to save power.
    var enableDepth: Bool {
        get { _enableDepth }
        set {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                self._enableDepth = newValue
                os_unfair_lock_unlock(&self.stateLock)
                self.updateFrameSemantics()
            }
        }
    }

    /// When true, requests `.personSegmentation` in the AR configuration so that
    /// `frame.segmentationBuffer` (the person-segmentation matte) is populated.
    /// Independent of ``enableDepth`` — both can be enabled at once.
    var enableMatte: Bool {
        get { _enableMatte }
        set {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                os_unfair_lock_lock(&self.stateLock)
                self._enableMatte = newValue
                os_unfair_lock_unlock(&self.stateLock)
                self.updateFrameSemantics()
            }
        }
    }

    /// Current camera tracking state (for downstream diagnostics).
    var trackingState: ARCamera.TrackingState {
        _session.currentFrame?.camera.trackingState ?? .notAvailable
    }

    // MARK: - Internal state

    private let _session = ARSession()
    private var _targetFPS: Double = 30
    private var emitInterval: Double = 1.0 / 30
    private var _enableDepth: Bool = true
    private var _enableMatte: Bool = false
    private var stateLock = os_unfair_lock()

    private var lastEmitTime: CFAbsoluteTime = 0
    private var frameSeq: UInt32 = 0

    // MARK: - Init / Lifecycle

    override init() {
        super.init()
        _session.delegate = self
    }

    /// Synchronously set the capture feature flags so that the *initial* configuration
    /// built by `start()` reflects them. The `enableDepth`/`enableMatte` property setters
    /// dispatch to main asynchronously, so assigning them immediately before a synchronous
    /// `start()` on the same thread races: `configuration()` would run first and read the
    /// stale defaults. That's invisible for depth (defaults on) but silently drops the
    /// matte (defaults off), so `.personSegmentation` is never requested. Call this before
    /// `start()`; the async property setters remain for live toggling once frames flow.
    func setCaptureFlags(enableDepth: Bool, enableMatte: Bool) {
        os_unfair_lock_lock(&stateLock)
        _enableDepth = enableDepth
        _enableMatte = enableMatte
        os_unfair_lock_unlock(&stateLock)
    }

    /// Start the AR session. Call once, typically from the view lifecycle.
    func start() {
        updateFrameSemantics()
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

        var enableDepth: Bool
        var enableMatte: Bool
        var interval: Double
        os_unfair_lock_lock(&stateLock)
        enableDepth = _enableDepth
        enableMatte = _enableMatte
        interval = emitInterval
        os_unfair_lock_unlock(&stateLock)

        guard elapsed >= interval else { return }

        lastEmitTime = now

        // --- Increment sequence (wraps naturally at UInt32.max) ---
        frameSeq &+= 1
        let seq = frameSeq

        // --- Timestamp in microseconds ---
        let timestampUs = UInt64(frame.timestamp * 1_000_000)

        // --- Depth buffers (nil when disabled or not available this frame) ---
        let depth: CVPixelBuffer?
        let confidence: CVPixelBuffer?
        if enableDepth, let sceneDepth = frame.sceneDepth {
            depth = sceneDepth.depthMap
            confidence = sceneDepth.confidenceMap
        } else {
            depth = nil
            confidence = nil
        }

        // --- Person-segmentation matte (nil when disabled or not available this frame) ---
        let segmentation: CVPixelBuffer?
        if enableMatte {
            segmentation = frame.segmentationBuffer
        } else {
            segmentation = nil
        }

        let captured = CapturedFrame(
            frameSeq: seq,
            captureTimestampUs: timestampUs,
            colorPixelBuffer: frame.capturedImage,
            depthPixelBuffer: depth,
            confidencePixelBuffer: confidence,
            segmentationPixelBuffer: segmentation,
            transform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            imageResolution: frame.camera.imageResolution
        )

        onFrameCaptured(captured)
    }

    // MARK: - Private

    private func configuration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        os_unfair_lock_lock(&stateLock)
        let depthEnabled = _enableDepth
        let matteEnabled = _enableMatte
        let targetFPS = _targetFPS
        os_unfair_lock_unlock(&stateLock)
        // .sceneDepth and .personSegmentation are independent semantics; either or both
        // may be requested. Build the set from whichever features are enabled.
        var frameSemantics: ARConfiguration.FrameSemantics = []
        if depthEnabled { frameSemantics.insert(.sceneDepth) }
        if matteEnabled { frameSemantics.insert(.personSegmentation) }
        config.frameSemantics = frameSemantics

        // ARKit runs the camera — and therefore the per-frame scene-depth and
        // person-segmentation passes — at the capture format's frame rate, regardless
        // of our emission throttle. The default format is typically 60 fps, so at a
        // 30 fps (or lower) target we compute the matte/depth roughly twice as often
        // as we ever emit. Pin the lowest-frame-rate format at the default resolution
        // that still keeps up with the target, cutting that wasted compute at the
        // source (this is the load behind ARKit's "resource constraints" warning).
        if let videoFormat = Self.selectVideoFormat(targetFPS: targetFPS) {
            config.videoFormat = videoFormat
            print("[ARCaptureController] Video format: \(Int(videoFormat.imageResolution.width))x\(Int(videoFormat.imageResolution.height)) @ \(videoFormat.framesPerSecond)fps (emit target \(String(format: "%.0f", targetFPS))fps)")
        }
        return config
    }

    /// Choose an `ARVideoFormat` that keeps the default capture resolution but runs at
    /// the lowest supported frame rate ≥ `targetFPS`. Keeping the resolution identical
    /// leaves the color/encoder path unchanged while reducing how often ARKit computes
    /// scene depth and the person-segmentation matte. Returns nil when no formats are
    /// reported, leaving ARKit's default in place.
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

    /// Re-run the current configuration with the latest depth setting.
    private func updateFrameSemantics() {
        if _session.currentFrame != nil {
            _session.run(configuration(), options: [])
        }
    }
}
