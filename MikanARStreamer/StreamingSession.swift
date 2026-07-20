import ARKit
import CoreMedia
import Foundation
import SwiftUI

// MARK: - Configuration

/// Configuration for a streaming session.
public struct StreamingConfig: Sendable {
    /// Target host IP address or hostname.
    public var host: String
    /// Base UDP port. Video → `basePort`, Depth → `basePort + 1`, Pose → `basePort + 2`.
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

    public init(
        host: String = "127.0.0.1",
        basePort: UInt16 = 5004,
        bitrate: Int = 6_000_000,
        fps: Int = 30,
        depthEnabled: Bool = true,
        sendConfidence: Bool = true
    ) {
        self.host = host
        self.basePort = basePort
        self.bitrate = bitrate
        self.fps = fps
        self.depthEnabled = depthEnabled
        self.sendConfidence = sendConfidence
    }
}

// MARK: - Session status

/// Aggregate connection status derived from the three underlying streamers.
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
    public let state: UDPStreamerState
    public let port: UInt16
}

/// Lightweight stats snapshot, safe to publish to the main thread.
public struct SessionStats: Sendable {
    public var video: StreamerStats
    public var depth: StreamerStats
    public var pose: StreamerStats
    public var framesCaptured: UInt64
    public var framesEncoded: UInt64
}

// MARK: - StreamingSession

/// Orchestrates a full streaming session: capture → encode → packetize → send.
///
/// Owns one ``ARCaptureController``, one ``H264Encoder``, three ``UDPStreamer``
/// instances, and wires them together. Depth and pose packets are sent immediately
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

    /// Per-streamer state tracker (indexed by port offset: 0=video, 1=depth, 2=pose).
    /// Mutated on _statusQueue only.
    private var streamerStates: [Int: UDPStreamerState] = [:]

    /// Serial queue for recomputing aggregate status after a streamer state change.
    private let _statusQueue = DispatchQueue(label: "com.mikan.ARStreamer.SessionStatus")

    /// Monotonic frame counter for stats.
    private var _framesCaptured: UInt64 = 0
    /// Monotonic encode counter for stats.
    private var _framesEncoded: UInt64 = 0

    /// Current streaming config (nil when stopped).
    private var _config: StreamingConfig?

    /// Whether the session is currently running.
    private var _running: Bool = false

    // MARK: - Init

    /// - Parameters carry the *initial* streamer host/port. These are overridden by
    ///   the config passed to ``start(config:)``, so the streamers are (re)created
    ///   for the configured endpoint each time a session starts.
    public init(host: String = "127.0.0.1", basePort: UInt16 = 5004) {
        self.videoStreamer = UDPStreamer(host: host, port: basePort)
        self.depthStreamer = UDPStreamer(host: host, port: basePort &+ 1)
        self.poseStreamer = UDPStreamer(host: host, port: basePort &+ 2)

        self.stats = SessionStats(
            video: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort),
            depth: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort &+ 1),
            pose: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort &+ 2),
            framesCaptured: 0,
            framesEncoded: 0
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

        _config = config
        _running = true
        _framesCaptured = 0
        _framesEncoded = 0
        // The encoder session is torn down on stop(); force it to be recreated on the
        // first frame of this session so that stop()/start() can be cycled repeatedly.
        _encoderInitialized = false
        streamerStates = [0: .connecting, 1: .connecting, 2: .connecting]

        // (Re)create the UDP streamers for this session's configured endpoint.
        recreateStreamers(host: config.host, basePort: config.basePort)

        // Apply capture settings.
        captureController.targetFPS = Double(config.fps)
        captureController.enableDepth = config.depthEnabled

        // Create the H.264 encoder session. We don't know the pixel dimensions yet
        // (they come from the first AR frame), so we lazily create it on first frame.
        // For now, set up the encoder callback.
        encoder.onEncodedFrame = { [weak self] encoded in
            self?.handleEncodedFrame(encoded)
        }

        // Start the three UDP connections.
        videoStreamer.start()
        depthStreamer.start()
        poseStreamer.start()

        // Wire the frame-captured callback.
        captureController.onFrameCaptured = { [weak self] frame in
            self?.processFrame(frame)
        }

        // Start AR capture.
        captureController.start()

        updateConnectionStatus()
    }

    /// Stop the streaming session. Drains in-flight work and resets state.
    public func stop() {
        guard _running else { return }
        _running = false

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

        connectionStatus = .stopped
    }

    /// Return the underlying ARSession for overlay views.
    public func arSession() -> ARSession {
        captureController.session()
    }

    /// Take a fresh stats snapshot and publish it on the main thread.
    public func refreshStats() {
        let newStats = SessionStats(
            video: StreamerStats(
                packetsSent: videoStreamer.packetsSent,
                bytesSent: videoStreamer.bytesSent,
                state: videoStreamer.state,
                port: videoStreamer.port
            ),
            depth: StreamerStats(
                packetsSent: depthStreamer.packetsSent,
                bytesSent: depthStreamer.bytesSent,
                state: depthStreamer.state,
                port: depthStreamer.port
            ),
            pose: StreamerStats(
                packetsSent: poseStreamer.packetsSent,
                bytesSent: poseStreamer.bytesSent,
                state: poseStreamer.state,
                port: poseStreamer.port
            ),
            framesCaptured: _framesCaptured,
            framesEncoded: _framesEncoded
        )

        DispatchQueue.main.async { [weak self] in
            self?.stats = newStats
        }
    }

    // MARK: - Frame processing

    /// Called on ARKit's capture thread for each throttled frame. Must be fast.
    private func processFrame(_ frame: CapturedFrame) {
        _framesCaptured &+= 1

        guard let config = _config else { return }

        // Lazily create the encoder session on first frame (we need pixel dimensions).
        if _config != nil, !_encoderInitialized {
            let width = CVPixelBufferGetWidth(frame.colorPixelBuffer)
            let height = CVPixelBufferGetHeight(frame.colorPixelBuffer)
            encoder.start(width: width, height: height, bitrate: config.bitrate, fps: config.fps)
            _encoderInitialized = true
        }

        // --- Video channel: submit to H264 encoder ---
        encoder.encode(frame: frame)

        // --- Depth channel (immediate, no encoder dependency) ---
        if config.depthEnabled, let depthBuffer = frame.depthPixelBuffer {
            // Pass nil when confidence streaming is off — DepthPacketFramer substitutes
            // an all-high-confidence placeholder rather than the captured plane.
            let confidenceBuffer = config.sendConfidence ? frame.confidencePixelBuffer : nil
            let packets = DepthPacketFramer.buildDepthPackets(
                frameSeq: frame.frameSeq,
                timestampUs: frame.captureTimestampUs,
                depthPixelBuffer: depthBuffer,
                confidencePixelBuffer: confidenceBuffer
            )
            for packet in packets {
                depthStreamer.send(packet)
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
        _framesEncoded &+= 1

        let rtpPackets = packetizer.packetize(encoded)
        for rtpPacket in rtpPackets {
            videoStreamer.send(rtpPacket)
        }

        // Refresh stats after encoding.
        refreshStats()
    }

    // MARK: - Encoder initialization tracking

    /// Whether the encoder session has been created (lazy init on first frame).
    private var _encoderInitialized: Bool = false

    // MARK: - Streamer lifecycle

    /// Tear down and recreate the three UDP streamers bound to the given endpoint,
    /// then re-wire their state-change callbacks. Called from ``start(config:)`` so
    /// the config's `host`/`basePort` take effect (streamers can't be re-pointed in place).
    private func recreateStreamers(host: String, basePort: UInt16) {
        videoStreamer.stop()
        depthStreamer.stop()
        poseStreamer.stop()

        videoStreamer = UDPStreamer(host: host, port: basePort)
        depthStreamer = UDPStreamer(host: host, port: basePort &+ 1)
        poseStreamer = UDPStreamer(host: host, port: basePort &+ 2)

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

    /// Recompute aggregate status from the three streamer states. Called on _statusQueue.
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

        if states[0] == .ready, states[1] == .ready, states[2] == .ready {
            publishStatus(.ready)
            return
        }

        publishStatus(.connecting)
        refreshStats()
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
