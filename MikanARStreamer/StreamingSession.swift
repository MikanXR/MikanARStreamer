import ARKit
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

    public init(
        host: String = "127.0.0.1",
        basePort: UInt16 = 5004,
        bitrate: Int = 6_000_000,
        fps: Int = 30,
        depthEnabled: Bool = true
    ) {
        self.host = host
        self.basePort = basePort
        self.bitrate = bitrate
        self.fps = fps
        self.depthEnabled = depthEnabled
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
}

// MARK: - StreamingSession

/// Orchestrates a full streaming session: capture → encode → packetize → send.
///
/// Owns one ``ARCaptureController``, three ``UDPStreamer`` instances, and wires them
/// together. Depth and pose packets are sent immediately on the capture thread; video
/// packets are sent asynchronously when the encoder produces a frame.
///
/// > Note: H.264 encoding (Track A7) and RTP packetization (Track A8) are not yet
/// > implemented. The encoder hook is a no-op placeholder; video UDPStreamer exists
/// > but receives no traffic until A7/A8 land.
public final class StreamingSession: ObservableObject, @unchecked Sendable {

    // MARK: - Published state (UI bindings)

    /// Aggregate connection status for the UI's connection indicator.
    @Published public var connectionStatus: SessionConnectionStatus = .stopped

    /// Latest stats snapshot (updated periodically or on state transitions).
    @Published public var stats: SessionStats

    // MARK: - Internal components

    private let captureController = ARCaptureController()
    private let videoStreamer: UDPStreamer
    private let depthStreamer: UDPStreamer
    private let poseStreamer: UDPStreamer

    /// Per-streamer state tracker (indexed by port offset: 0=video, 1=depth, 2=pose).
    /// Mutated on _statusQueue only.
    private var streamerStates: [Int: UDPStreamerState] = [:]

    /// Serial queue for recomputing aggregate status after a streamer state change.
    private let _statusQueue = DispatchQueue(label: "com.mikan.ARStreamer.SessionStatus")

    /// Monotonic frame counter for stats.
    private var _framesCaptured: UInt64 = 0

    /// Current streaming config (nil when stopped).
    private var _config: StreamingConfig?

    /// Whether the session is currently running.
    private var _running: Bool = false

    // MARK: - Init

    public init(host: String, basePort: UInt16) {
        self.videoStreamer = UDPStreamer(host: host, port: basePort)
        self.depthStreamer = UDPStreamer(host: host, port: basePort &+ 1)
        self.poseStreamer = UDPStreamer(host: host, port: basePort &+ 2)

        self.stats = SessionStats(
            video: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort),
            depth: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort &+ 1),
            pose: StreamerStats(packetsSent: 0, bytesSent: 0, state: .connecting, port: basePort &+ 2),
            framesCaptured: 0
        )

        setupStreamerCallbacks()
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
        streamerStates = [0: .connecting, 1: .connecting, 2: .connecting]

        // Apply capture settings.
        captureController.targetFPS = Double(config.fps)
        captureController.enableDepth = config.depthEnabled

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
            framesCaptured: _framesCaptured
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

        // --- Depth channel (immediate, no encoder dependency) ---
        // Depth packets for a frameSeq may arrive at Mikan *before* the corresponding
        // video packets (which wait on async encoding). Mikan correlates by frameSeq
        // with a completion timeout, so arrival order doesn't matter.
        if config.depthEnabled, let depthBuffer = frame.depthPixelBuffer {
            let packets = DepthPacketFramer.buildDepthPackets(
                frameSeq: frame.frameSeq,
                timestampUs: frame.captureTimestampUs,
                depthPixelBuffer: depthBuffer,
                confidencePixelBuffer: frame.confidencePixelBuffer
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

        // --- Video channel (placeholder — wired to H264 encoder in Track A7) ---
        // TODO(A7): Call H264Encoder.encode(frame.colorPixelBuffer, ...) here.
        // The encoder's onEncodedFrame callback will extract NAL units, packetize
        // them into RTP packets (Track A8), and send via videoStreamer.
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

    /// Invoked on each streamer's internal queue when its state changes.
    private func onStreamerStateChange(portOffset: Int, state: UDPStreamerState) {
        // Record the new state, then recompute aggregate status on our serial queue.
        streamerStates[portOffset] = state
        _statusQueue.async { [weak self] in
            self?.updateConnectionStatus()
        }
    }

    /// Recompute aggregate status from the three streamer states. Called on _statusQueue.
    private func updateConnectionStatus() {
        let states = streamerStates

        // If any streamer failed, report the first failure.
        if let failedState = states.first(where: { _, s in s.isFailure }) {
            let reason: String
            switch failedState.value {
            case .failed(let msg): reason = msg
            default: reason = "Connection failed"
            }
            publishStatus(.failed(reason))
            return
        }

        // All three ready → session is ready.
        if states[0] == .ready, states[1] == .ready, states[2] == .ready {
            publishStatus(.ready)
            return
        }

        // Otherwise still connecting.
        publishStatus(.connecting)

        // Refresh stats on any state transition.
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
