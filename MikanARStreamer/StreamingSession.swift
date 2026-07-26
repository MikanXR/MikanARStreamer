import ARKit
import CoreMedia
import Foundation
import SwiftUI
import os

// MARK: - Configuration

/// Configuration for a streaming session.
public struct StreamingConfig: Sendable {
    /// Target host IP address or hostname.
    public var host: String
    /// Base UDP port. Video → `basePort`, Depth → `basePort + 1`, Pose → `basePort + 2`,
    /// Matte → `basePort + 3`.
    public var basePort: UInt16
    /// Target video bitrate in bits-per-second.
    public var bitrate: Int
    /// Target capture frame rate.
    public var fps: Int
    /// Whether to capture and stream scene-depth data.
    public var depthEnabled: Bool
    /// Whether to include the per-pixel confidence plane in depth packets.
    /// Ignored when ``depthEnabled`` is `false`. When `false`, depth packets carry a
    /// trivial all-high-confidence placeholder plane (the wire format always includes
    /// a confidence section), matching ``DepthPacketFramer``'s `nil`-confidence convention.
    public var sendConfidence: Bool
    /// Whether to capture and stream the person-segmentation matte (a 0/1 stencil) at its
    /// native resolution on the dedicated matte channel (`basePort + 3`). The matte gates
    /// depth upsampling at person silhouettes downstream (MikanXR). Silently a no-op when the
    /// device doesn't support `.personSegmentation` (ARKit returns no segmentation buffer).
    ///
    /// Note: unlike depth/confidence, the matte no longer rides on the depth payload — it has
    /// its own UDP channel, so it is NOT gated by ``depthEnabled``.
    public var matteEnabled: Bool

    public init(
        host: String = "127.0.0.1",
        basePort: UInt16 = 5004,
        bitrate: Int = 6_000_000,
        fps: Int = 30,
        depthEnabled: Bool = true,
        sendConfidence: Bool = true,
        matteEnabled: Bool = false
    ) {
        self.host = host
        self.basePort = basePort
        self.bitrate = bitrate
        self.fps = fps
        self.depthEnabled = depthEnabled
        self.sendConfidence = sendConfidence
        self.matteEnabled = matteEnabled
    }
}

// MARK: - Session status

/// Aggregate connection status derived from the four underlying streamers.
public enum SessionConnectionStatus: Sendable, Equatable {
    case connecting
    case ready
    case failed(String)
    case stopped

    public static func == (lhs: SessionConnectionStatus, rhs: SessionConnectionStatus) -> Bool {
        switch (lhs, rhs) {
        case (.connecting, .connecting), (.ready, .ready), (.stopped, .stopped):
            return true
        case let (.failed(a), .failed(b)):
            return a == b
        default:
            return false
        }
    }
}

/// Per-streamer stats for diagnostics.
public struct StreamerStats: Sendable {
    public let packetsSent: UInt64
    public let bytesSent: UInt64
    public let sendErrors: UInt64
    public let state: UDPStreamerState
    public let port: UInt16
}

/// Lightweight stats snapshot, safe to publish to the main thread.
/// Rolling values (`measuredFPS`, `videoBitrateBps`, `rvlCompressionRatio`) are
/// sampled at ~2 Hz over the previous interval, not per-frame.
public struct SessionStats: Sendable {
    public var video: StreamerStats
    public var depth: StreamerStats
    public var pose: StreamerStats
    public var matte: StreamerStats
    public var framesCaptured: UInt64
    public var framesEncoded: UInt64
    /// Measured emission rate over the last sampling interval (frames/sec).
    public var measuredFPS: Double
    /// Estimated video send rate over the last sampling interval (bits/sec).
    public var videoBitrateBps: Double
    /// RVL depth compression ratio (raw ÷ compressed); 0 when no depth this interval.
    public var rvlCompressionRatio: Double
    /// Cumulative count of frames where depth was requested but ARKit returned nil.
    public var depthNilCount: UInt64
    /// Cumulative count of frames dropped because per-frame processing couldn't keep
    /// up (drop-if-busy backpressure). Expected to stay at/near 0 in healthy operation.
    public var framesDropped: UInt64
    /// Cumulative count of failed UDP sends across all four channels.
    public var sendErrors: UInt64
}

// MARK: - StreamingSession

/// Orchestrates a full streaming session: capture → encode → packetize → send.
///
/// Owns one ``ARCaptureController``, one ``H264Encoder``, four ``UDPStreamer``
/// instances, and wires them together. Depth, pose, and matte packets are sent immediately
/// on the capture thread; video packets are sent asynchronously when the encoder
/// produces a frame.
///
/// - Depth/pose packets for a `frameSeq` may arrive at Mikan *before* the
///   corresponding (asynchronously encoded) video packets — Mikan correlates
///   by `frameSeq` with a completion timeout, so arrival order doesn't matter.
/// - Stopping mid-encode flushes in-flight frames via `VTCompressionSessionCompleteFrames`
///   then invalidates the session.
public final class StreamingSession: ObservableObject, @unchecked Sendable {

    // MARK: - Published state (UI bindings)

    /// Aggregate connection status for the UI's connection indicator.
    @Published public var connectionStatus: SessionConnectionStatus = .stopped

    /// Latest stats snapshot (updated periodically or on state transitions).
    @Published public var stats: SessionStats

    // MARK: - Internal components

    private let captureController = ARCaptureController()
    private let encoder = H264Encoder()
    private let packetizer = H264RTPPacketizer()
    // Recreated on each `start(config:)` to honor the config's host/basePort.
    private var videoStreamer: UDPStreamer
    private var depthStreamer: UDPStreamer
    private var poseStreamer: UDPStreamer
    private var matteStreamer: UDPStreamer

    /// Per-streamer state tracker (indexed by port offset: 0=video, 1=depth, 2=pose, 3=matte).
    /// Mutated on _statusQueue only.
    private var streamerStates: [Int: UDPStreamerState] = [:]

    /// Serial queue for recomputing aggregate status after a streamer state change.
    private let _statusQueue = DispatchQueue(label: "com.mikan.ARStreamer.SessionStatus")

    /// Serial queue for per-frame processing (depth packing, RVL, matte resample, UDP
    /// sends). Keeps that work off ARKit's capture-delegate thread — blocking there
    /// throttles world tracking (ARKit's "resource constraints" warning). Frames are
    /// dropped rather than queued when this is busy (see `enqueueFrame`), so at most one
    /// frame's ARKit-owned pixel buffers are retained past the delegate callback.
    private let _frameQueue = DispatchQueue(label: "com.mikan.ARStreamer.FrameProcessing", qos: .userInitiated)

    // `_framesCaptured`/`_framesEncoded`/`_rawDepthBytes`/`_compressedDepthBytes`/
    // `_depthNilCount`/`_encoderInitialized`/`_config` below are written from at
    // least three different threads (`_frameQueue` via `processFrame`, plus the
    // ARKit capture-delegate thread itself via `enqueueFrame`; `H264Encoder`'s
    // internal queue via `handleEncodedFrame`; and `_statusQueue` via
    // `sampleStats`/`publishStats`), plus reset from the main thread in `start()`. `@unchecked Sendable` on this class only silences the
    // compiler's Sendable check — it does not make these accesses safe on its own,
    // so every access to a field below goes through `_stateLock` (same pattern as
    // `ARCaptureController`'s `stateLock`).
    private var _stateLock = os_unfair_lock()

    /// Monotonic frame counter for stats. Guarded by `_stateLock`.
    private var _framesCaptured: UInt64 = 0
    /// Monotonic encode counter for stats. Guarded by `_stateLock`.
    private var _framesEncoded: UInt64 = 0
    /// Cumulative raw (uncompressed) depth bytes seen — for the RVL ratio. Guarded by `_stateLock`.
    private var _rawDepthBytes: UInt64 = 0
    /// Cumulative RVL-compressed depth bytes produced — for the RVL ratio. Guarded by `_stateLock`.
    private var _compressedDepthBytes: UInt64 = 0
    /// Cumulative count of frames where depth was requested but ARKit returned nil. Guarded by `_stateLock`.
    private var _depthNilCount: UInt64 = 0
    /// True while a frame is being processed on `_frameQueue`; drives the drop-if-busy
    /// backpressure in `enqueueFrame`. Guarded by `_stateLock`.
    private var _frameProcessingBusy: Bool = false
    /// Cumulative count of frames dropped because processing was still busy. Guarded by `_stateLock`.
    private var _framesDropped: UInt64 = 0
    /// One-shot guard so we log the native matte resolution only once per session
    /// (diagnostic: confirms the true resolution of ARKit's segmentation buffer).
    /// Guarded by `_stateLock`.
    private var _matteDimsLogged: Bool = false

    // MARK: - Rolling-stats sampling (owned by _statusQueue via the timer)

    /// ~2 Hz sampling interval — stats update at this cadence, never per-frame.
    private let statsInterval: TimeInterval = 0.5
    private var _statsTimer: DispatchSourceTimer?
    private var _lastStatsTime: CFTimeInterval = 0
    private var _lastFramesCaptured: UInt64 = 0
    private var _lastVideoBytes: UInt64 = 0
    private var _lastRawDepthBytes: UInt64 = 0
    private var _lastCompressedDepthBytes: UInt64 = 0

    /// Current streaming config (nil when stopped). Guarded by `_stateLock` — written
    /// on the main thread in `start()`, read on `_frameQueue` in `processFrame`.
    private var _config: StreamingConfig?

    /// Pending request for the next real-data RVL test-vector capture (ticket A9
    /// follow-up - see `RVLTestVectorExporter`), or nil. One-shot: set from the main
    /// thread by `captureNextDepthFrameAsTestVector`, consumed and cleared on
    /// `_frameQueue` in `processFrame` the next time a depth buffer arrives -
    /// guarded by `_stateLock` like `_config` above, for the same cross-thread reason
    /// (the callback closure crosses threads too, not just the description).
    private var _pendingTestVectorCapture: (description: String, onCaptured: (Result<String, Error>) -> Void)?

    /// Whether the session is currently running. Only ever read/written from the main
    /// thread (`start()`/`stop()`), so unlike the fields above this needs no lock.
    private var _running: Bool = false

    // MARK: - Init

    /// - Parameters carry the *initial* streamer host/port. These are overridden by
    ///   the config passed to ``start(config:)``, so the streamers are (re)created
    ///   for the configured endpoint each time a session starts.
    public init(host: String = "127.0.0.1", basePort: UInt16 = 5004) {
        self.videoStreamer = UDPStreamer(host: host, port: basePort)
        self.depthStreamer = UDPStreamer(host: host, port: basePort &+ 1)
        self.poseStreamer = UDPStreamer(host: host, port: basePort &+ 2)
        self.matteStreamer = UDPStreamer(host: host, port: basePort &+ 3)

        self.stats = SessionStats(
            video: StreamerStats(packetsSent: 0, bytesSent: 0, sendErrors: 0, state: .connecting, port: basePort),
            depth: StreamerStats(packetsSent: 0, bytesSent: 0, sendErrors: 0, state: .connecting, port: basePort &+ 1),
            pose: StreamerStats(packetsSent: 0, bytesSent: 0, sendErrors: 0, state: .connecting, port: basePort &+ 2),
            matte: StreamerStats(packetsSent: 0, bytesSent: 0, sendErrors: 0, state: .connecting, port: basePort &+ 3),
            framesCaptured: 0,
            framesEncoded: 0,
            measuredFPS: 0,
            videoBitrateBps: 0,
            rvlCompressionRatio: 0,
            depthNilCount: 0,
            framesDropped: 0,
            sendErrors: 0
        )

        setupStreamerCallbacks()
        setupEncoderCallback()
    }

    // MARK: - Public API

    /// Start (or restart) a streaming session with the given configuration.
    public func start(config: StreamingConfig) {
        guard !_running else {
            print("[StreamingSession] Session already running — ignoring duplicate start()")
            return
        }

        _running = true

        os_unfair_lock_lock(&_stateLock)
        _config = config
        _framesCaptured = 0
        _framesEncoded = 0
        _rawDepthBytes = 0
        _compressedDepthBytes = 0
        _depthNilCount = 0
        _frameProcessingBusy = false
        _framesDropped = 0
        _matteDimsLogged = false
        // The encoder session is torn down on stop(); force it to be recreated on the
        // first frame of this session so that stop()/start() can be cycled repeatedly.
        _encoderInitialized = false
        os_unfair_lock_unlock(&_stateLock)

        streamerStates = [0: .connecting, 1: .connecting, 2: .connecting, 3: .connecting]

        // (Re)create the UDP streamers for this session's configured endpoint.
        recreateStreamers(host: config.host, basePort: config.basePort)

        // Apply capture settings. Depth/matte flags are set synchronously (not via the
        // async property setters) so start()'s initial AR configuration actually includes
        // them - otherwise the matte, which defaults off, is silently never requested.
        captureController.targetFPS = Double(config.fps)
        captureController.setCaptureFlags(enableDepth: config.depthEnabled, enableMatte: config.matteEnabled)

        // Create the H.264 encoder session. We don't know the pixel dimensions yet
        // (they come from the first AR frame), so we lazily create it on first frame.
        // For now, set up the encoder callback.
        encoder.onEncodedFrame = { [weak self] encoded in
            self?.handleEncodedFrame(encoded)
        }

        // Start the four UDP connections.
        videoStreamer.start()
        depthStreamer.start()
        poseStreamer.start()
        matteStreamer.start()

        // Wire the frame-captured callback. This runs on ARKit's capture-delegate
        // thread, so it only hands off to `_frameQueue` and returns immediately.
        captureController.onFrameCaptured = { [weak self] frame in
            self?.enqueueFrame(frame)
        }

        // Start AR capture.
        captureController.start()

        startStatsTimer()
        updateConnectionStatus()
    }

    /// Stop the streaming session. Drains in-flight work and resets state.
    public func stop() {
        guard _running else { return }
        _running = false

        stopStatsTimer()

        // Stop AR capture first — no more frames will arrive.
        captureController.stop()
        captureController.onFrameCaptured = { _ in }

        // Flush and tear down the encoder — delivers any in-flight frames before
        // the session is invalidated.
        encoder.flush()
        encoder.stop()
        encoder.onEncodedFrame = { _ in }

        // Cancel all UDP connections.
        videoStreamer.stop()
        depthStreamer.stop()
        poseStreamer.stop()
        matteStreamer.stop()

        connectionStatus = .stopped
    }

    /// Requests that the next depth frame be captured as a real-data RVL test
    /// vector (ticket A9 follow-up - see `RVLTestVectorExporter`). One-shot: the
    /// request is cleared after the next frame with a depth buffer, regardless of
    /// outcome, so a stuck/degraded-tracking frame can't leave it pending forever.
    /// `onCaptured` is called on the main thread with the result.
    public func captureNextDepthFrameAsTestVector(description: String, onCaptured: @escaping (Result<String, Error>) -> Void) {
        os_unfair_lock_lock(&_stateLock)
        _pendingTestVectorCapture = (description, onCaptured)
        os_unfair_lock_unlock(&_stateLock)
    }

    /// Return the underlying ARSession for overlay views.
    public func arSession() -> ARSession {
        captureController.session()
    }

    // MARK: - Stats sampling (2 Hz)

    /// Begin periodic (~2 Hz) stats sampling on `_statusQueue`.
    private func startStatsTimer() {
        stopStatsTimer()

        os_unfair_lock_lock(&_stateLock)
        _lastFramesCaptured = _framesCaptured
        _lastRawDepthBytes = _rawDepthBytes
        _lastCompressedDepthBytes = _compressedDepthBytes
        os_unfair_lock_unlock(&_stateLock)

        _lastStatsTime = CACurrentMediaTime()
        _lastVideoBytes = videoStreamer.bytesSent

        let timer = DispatchSource.makeTimerSource(queue: _statusQueue)
        timer.schedule(deadline: .now() + statsInterval, repeating: statsInterval)
        timer.setEventHandler { [weak self] in self?.sampleStats() }
        _statsTimer = timer
        timer.resume()
    }

    private func stopStatsTimer() {
        _statsTimer?.cancel()
        _statsTimer = nil
    }

    /// Compute rolling metrics over the last interval and publish a snapshot.
    /// Runs on `_statusQueue`; reads cross-thread counters via `_stateLock`.
    private func sampleStats() {
        let now = CACurrentMediaTime()
        let dt = now - _lastStatsTime
        guard dt > 0 else { return }

        os_unfair_lock_lock(&_stateLock)
        let framesNow = _framesCaptured
        let rawNow = _rawDepthBytes
        let compNow = _compressedDepthBytes
        os_unfair_lock_unlock(&_stateLock)
        let videoBytesNow = videoStreamer.bytesSent

        let fps = Double(framesNow &- _lastFramesCaptured) / dt
        let bitrate = Double(videoBytesNow &- _lastVideoBytes) * 8.0 / dt

        // Prefer the ratio over this interval; fall back to the cumulative ratio when
        // no depth arrived this tick so the overlay doesn't flicker to zero.
        let rawDelta = rawNow &- _lastRawDepthBytes
        let compDelta = compNow &- _lastCompressedDepthBytes
        let ratio: Double
        if compDelta > 0 {
            ratio = Double(rawDelta) / Double(compDelta)
        } else if compNow > 0 {
            ratio = Double(rawNow) / Double(compNow)
        } else {
            ratio = 0
        }

        _lastStatsTime = now
        _lastFramesCaptured = framesNow
        _lastVideoBytes = videoBytesNow
        _lastRawDepthBytes = rawNow
        _lastCompressedDepthBytes = compNow

        publishStats(measuredFPS: fps, videoBitrateBps: bitrate, rvlRatio: ratio)
    }

    /// Build a `SessionStats` snapshot from current counters and publish on main.
    private func publishStats(measuredFPS: Double, videoBitrateBps: Double, rvlRatio: Double) {
        let videoErrors = videoStreamer.sendErrors
        let depthErrors = depthStreamer.sendErrors
        let poseErrors = poseStreamer.sendErrors
        let matteErrors = matteStreamer.sendErrors

        os_unfair_lock_lock(&_stateLock)
        let framesCaptured = _framesCaptured
        let framesEncoded = _framesEncoded
        let depthNilCount = _depthNilCount
        let framesDropped = _framesDropped
        os_unfair_lock_unlock(&_stateLock)

        let newStats = SessionStats(
            video: StreamerStats(
                packetsSent: videoStreamer.packetsSent,
                bytesSent: videoStreamer.bytesSent,
                sendErrors: videoErrors,
                state: videoStreamer.state,
                port: videoStreamer.port
            ),
            depth: StreamerStats(
                packetsSent: depthStreamer.packetsSent,
                bytesSent: depthStreamer.bytesSent,
                sendErrors: depthErrors,
                state: depthStreamer.state,
                port: depthStreamer.port
            ),
            pose: StreamerStats(
                packetsSent: poseStreamer.packetsSent,
                bytesSent: poseStreamer.bytesSent,
                sendErrors: poseErrors,
                state: poseStreamer.state,
                port: poseStreamer.port
            ),
            matte: StreamerStats(
                packetsSent: matteStreamer.packetsSent,
                bytesSent: matteStreamer.bytesSent,
                sendErrors: matteErrors,
                state: matteStreamer.state,
                port: matteStreamer.port
            ),
            framesCaptured: framesCaptured,
            framesEncoded: framesEncoded,
            measuredFPS: measuredFPS,
            videoBitrateBps: videoBitrateBps,
            rvlCompressionRatio: rvlRatio,
            depthNilCount: depthNilCount,
            framesDropped: framesDropped,
            sendErrors: videoErrors &+ depthErrors &+ poseErrors &+ matteErrors
        )

        DispatchQueue.main.async { [weak self] in
            self?.stats = newStats
        }
    }

    // MARK: - Frame processing

    /// Hand a captured frame to `_frameQueue`, or drop it if the queue is still busy
    /// with the previous frame. Runs on ARKit's capture-delegate thread and returns
    /// immediately — all heavy work happens in `processFrame` off that thread. The
    /// drop-if-busy guard bounds retention of ARKit-owned pixel buffers to one frame,
    /// avoiding backlog that would starve ARKit's capture pool.
    private func enqueueFrame(_ frame: CapturedFrame) {
        os_unfair_lock_lock(&_stateLock)
        if _frameProcessingBusy {
            _framesDropped &+= 1
            os_unfair_lock_unlock(&_stateLock)
            return
        }
        _frameProcessingBusy = true
        os_unfair_lock_unlock(&_stateLock)

        _frameQueue.async { [weak self] in
            guard let self else { return }
            self.processFrame(frame)
            os_unfair_lock_lock(&self._stateLock)
            self._frameProcessingBusy = false
            os_unfair_lock_unlock(&self._stateLock)
        }
    }

    /// Processes one throttled frame: encode submit, depth packing/send, pose send.
    /// Runs on `_frameQueue` (never the ARKit capture thread) via `enqueueFrame`.
    private func processFrame(_ frame: CapturedFrame) {
        os_unfair_lock_lock(&_stateLock)
        _framesCaptured &+= 1
        let config = _config
        let needsEncoderInit = config != nil && !_encoderInitialized
        if needsEncoderInit {
            _encoderInitialized = true
        }
        os_unfair_lock_unlock(&_stateLock)

        guard let config else { return }

        // Lazily create the encoder session on first frame (we need pixel dimensions).
        if needsEncoderInit {
            let width = CVPixelBufferGetWidth(frame.colorPixelBuffer)
            let height = CVPixelBufferGetHeight(frame.colorPixelBuffer)
            encoder.start(width: width, height: height, bitrate: config.bitrate, fps: config.fps)
        }

        // --- Video channel: submit to H264 encoder ---
        encoder.encode(frame: frame)

        // --- Depth channel (immediate, no encoder dependency) ---
        if config.depthEnabled {
            if let depthBuffer = frame.depthPixelBuffer {
                // Fulfill a pending test-vector capture request (ticket A9 follow-up),
                // if any, using this frame's real depth data.
                os_unfair_lock_lock(&_stateLock)
                let pendingCapture = _pendingTestVectorCapture
                _pendingTestVectorCapture = nil
                os_unfair_lock_unlock(&_stateLock)
                if let pendingCapture {
                    do {
                        try RVLTestVectorExporter.capture(description: pendingCapture.description, depthPixelBuffer: depthBuffer)
                        let path = RVLTestVectorExporter.exportedFilePath
                        DispatchQueue.main.async { pendingCapture.onCaptured(.success(path)) }
                    } catch {
                        DispatchQueue.main.async { pendingCapture.onCaptured(.failure(error)) }
                    }
                }

                // Pass nil when confidence streaming is off — DepthPacketFramer substitutes
                // an all-high-confidence placeholder rather than the captured plane.
                let confidenceBuffer = config.sendConfidence ? frame.confidencePixelBuffer : nil
                // The matte no longer rides on the depth payload — it is streamed at native
                // resolution on its own channel (see the matte block below). The depth payload's
                // matte section therefore stays empty (matteLen == 0).
                let result = DepthPacketFramer.buildDepthPacketsWithStats(
                    frameSeq: frame.frameSeq,
                    timestampUs: frame.captureTimestampUs,
                    depthPixelBuffer: depthBuffer,
                    confidencePixelBuffer: confidenceBuffer
                )
                os_unfair_lock_lock(&_stateLock)
                _rawDepthBytes &+= UInt64(result.rawDepthBytes)
                _compressedDepthBytes &+= UInt64(result.compressedDepthBytes)
                os_unfair_lock_unlock(&_stateLock)
                for packet in result.packets {
                    depthStreamer.send(packet)
                }
            } else {
                // Depth was requested but ARKit returned nil this frame (e.g. degraded
                // tracking) — count it rather than reusing a stale buffer.
                os_unfair_lock_lock(&_stateLock)
                _depthNilCount &+= 1
                os_unfair_lock_unlock(&_stateLock)
            }
        }

        // --- Matte channel (immediate, own channel at basePort+3, native resolution) ---
        // Independent of depthEnabled: the matte is streamed on its own UDP channel and is
        // no longer piggybacked on the depth payload. No-op when the device provided no
        // segmentation buffer this frame (e.g. .personSegmentation unsupported/unavailable).
        if config.matteEnabled, let matteBuffer = frame.segmentationPixelBuffer {
            // One-shot diagnostic: log the segmentation buffer's TRUE native resolution.
            // ARKit's `.personSegmentation` stencil is often only 256x192 (the depth grid),
            // so "native" may already be low-res — which looks pixelated once upscaled on
            // the client. This line confirms the actual source resolution per device.
            os_unfair_lock_lock(&_stateLock)
            let shouldLogMatteDims = !_matteDimsLogged
            if shouldLogMatteDims { _matteDimsLogged = true }
            os_unfair_lock_unlock(&_stateLock)
            if shouldLogMatteDims {
                let mw = CVPixelBufferGetWidth(matteBuffer)
                let mh = CVPixelBufferGetHeight(matteBuffer)
                let dw = frame.depthPixelBuffer.map { CVPixelBufferGetWidth($0) } ?? 0
                let dh = frame.depthPixelBuffer.map { CVPixelBufferGetHeight($0) } ?? 0
                print("[StreamingSession] Native matte resolution: \(mw)x\(mh) (depth grid: \(dw)x\(dh))")
            }
            let mattePackets = MattePacketFramer.buildMattePackets(
                frameSeq: frame.frameSeq,
                timestampUs: frame.captureTimestampUs,
                mattePixelBuffer: matteBuffer
            )
            for packet in mattePackets {
                matteStreamer.send(packet)
            }
        }

        // --- Pose channel (always sent, immediate) ---
        let posePacket = PosePacketFramer.buildPosePacket(
            frameSeq: frame.frameSeq,
            timestampUs: frame.captureTimestampUs,
            transform: frame.transform,
            intrinsics: frame.intrinsics,
            imageResolution: frame.imageResolution
        )
        poseStreamer.send(posePacket)
    }

    // MARK: - Encoded frame handling

    /// Called on the encoder's internal queue when a frame is encoded.
    /// Extracts NAL units, packetizes them into RFC 6184 RTP packets,
    /// and sends each packet via the video UDP streamer.
    private func handleEncodedFrame(_ encoded: EncodedFrame) {
        os_unfair_lock_lock(&_stateLock)
        _framesEncoded &+= 1
        os_unfair_lock_unlock(&_stateLock)

        let rtpPackets = packetizer.packetize(encoded)
        for rtpPacket in rtpPackets {
            videoStreamer.send(rtpPacket)
        }
        // Stats are published by the 2 Hz timer, not per encoded frame.
    }

    // MARK: - Encoder initialization tracking

    /// Whether the encoder session has been created (lazy init on first frame).
    /// Guarded by `_stateLock` — written on the main thread in `start()`, read/written
    /// on `_frameQueue` in `processFrame`.
    private var _encoderInitialized: Bool = false

    // MARK: - Streamer lifecycle

    /// Tear down and recreate the four UDP streamers bound to the given endpoint,
    /// then re-wire their state-change callbacks. Called from ``start(config:)`` so
    /// the config's `host`/`basePort` take effect (streamers can't be re-pointed in place).
    private func recreateStreamers(host: String, basePort: UInt16) {
        videoStreamer.stop()
        depthStreamer.stop()
        poseStreamer.stop()
        matteStreamer.stop()

        videoStreamer = UDPStreamer(host: host, port: basePort)
        depthStreamer = UDPStreamer(host: host, port: basePort &+ 1)
        poseStreamer = UDPStreamer(host: host, port: basePort &+ 2)
        matteStreamer = UDPStreamer(host: host, port: basePort &+ 3)

        setupStreamerCallbacks()
    }

    // MARK: - Streamer state tracking

    /// Wire up state-change callbacks on each streamer (called from init).
    private nonisolated func setupStreamerCallbacks() {
        videoStreamer.stateChanged = { [weak self] state in
            self?.onStreamerStateChange(portOffset: 0, state: state)
        }
        depthStreamer.stateChanged = { [weak self] state in
            self?.onStreamerStateChange(portOffset: 1, state: state)
        }
        poseStreamer.stateChanged = { [weak self] state in
            self?.onStreamerStateChange(portOffset: 2, state: state)
        }
        matteStreamer.stateChanged = { [weak self] state in
            self?.onStreamerStateChange(portOffset: 3, state: state)
        }
    }

    /// Wire up the encoder's output callback (called from init).
    private nonisolated func setupEncoderCallback() {
        encoder.onEncodedFrame = { [weak self] encoded in
            self?.handleEncodedFrame(encoded)
        }
    }

    /// Invoked on each streamer's internal queue when its state changes.
    private func onStreamerStateChange(portOffset: Int, state: UDPStreamerState) {
        streamerStates[portOffset] = state
        _statusQueue.async { [weak self] in
            self?.updateConnectionStatus()
        }
    }

    /// Recompute aggregate status from the four streamer states. Called on _statusQueue.
    private func updateConnectionStatus() {
        let states = streamerStates

        if let failedState = states.first(where: { _, s in s.isFailure }) {
            let reason: String
            switch failedState.value {
            case .failed(let msg): reason = msg
            default: reason = "Connection failed"
            }
            publishStatus(.failed(reason))
            return
        }

        if states[0] == .ready, states[1] == .ready, states[2] == .ready, states[3] == .ready {
            publishStatus(.ready)
            return
        }

        publishStatus(.connecting)
    }

    private func publishStatus(_ status: SessionConnectionStatus) {
        DispatchQueue.main.async { [weak self] in
            self?.connectionStatus = status
        }
    }
}

// MARK: - Helpers

private extension UDPStreamerState {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
