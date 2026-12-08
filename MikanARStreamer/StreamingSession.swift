import ARKit
import CoreMedia
import Foundation
import QuartzCore
import SwiftUI
import os

// MARK: - Configuration

/// Configuration for a streaming session.
public struct StreamingConfig: Sendable {
    /// Target host IP address or hostname.
    public var host: String
    /// Base UDP port for the video RTP stream. Pose rides inside that stream's own
    /// per-packet RTP header extension (see ``H264RTPPacketizer``) — there is no
    /// longer a separate pose UDP channel.
    public var basePort: UInt16
    /// Target video bitrate in bits-per-second.
    public var bitrate: Int
    /// Target capture frame rate.
    public var fps: Int

    public init(
        host: String = "127.0.0.1",
        basePort: UInt16 = 5004,
        bitrate: Int = 6_000_000,
        fps: Int = 30
    ) {
        self.host = host
        self.basePort = basePort
        self.bitrate = bitrate
        self.fps = fps
    }
}

// MARK: - Session status

/// Aggregate connection status derived from the underlying streamers.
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

/// What a movie recording is doing, for the capture screen's controls.
public enum RecordingState: Sendable, Equatable {
    case idle
    case recording(since: Date)
    /// The writer is flushing to disk; the file is not yet complete.
    case finishing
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
/// Rolling values (`measuredFPS`, `videoBitrateBps`) are sampled at ~2 Hz over the
/// previous interval, not per-frame.
public struct SessionStats: Sendable {
    public var video: StreamerStats
    public var framesCaptured: UInt64
    public var framesEncoded: UInt64
    /// Measured emission rate over the last sampling interval (frames/sec).
    public var measuredFPS: Double
    /// Estimated video send rate over the last sampling interval (bits/sec).
    public var videoBitrateBps: Double
    /// Cumulative count of frames dropped because per-frame processing couldn't keep
    /// up (drop-if-busy backpressure). Expected to stay at/near 0 in healthy operation.
    public var framesDropped: UInt64
    /// Cumulative count of failed UDP sends on the video channel.
    public var sendErrors: UInt64
}

// MARK: - StreamingSession

/// Orchestrates a full streaming session: capture → encode → packetize → send.
///
/// Owns one ``ARCaptureController``, one ``H264Encoder``, and one ``UDPStreamer``
/// for the video RTP stream, and wires them together. Pose is captured
/// synchronously per frame and bridged (via `_pendingPoses`) across the encoder's
/// async boundary so it can be embedded directly in that same frame's outgoing RTP
/// packets (see ``H264RTPPacketizer``) — there is no separate pose channel.
///
/// - Stopping mid-encode flushes in-flight frames via `VTCompressionSessionCompleteFrames`
///   then invalidates the session.
public final class StreamingSession: ObservableObject, @unchecked Sendable {

    // MARK: - Published state (UI bindings)

    /// Aggregate connection status for the UI's connection indicator.
    @Published public var connectionStatus: SessionConnectionStatus = .stopped

    /// Latest stats snapshot (updated periodically or on state transitions).
    @Published public var stats: SessionStats

    /// What the movie recorder is doing. Main thread only, like `connectionStatus`.
    @Published public var recordingState: RecordingState = .idle

    /// File name of the last capture packed, for the capture screen to confirm
    /// a take landed. Main thread only.
    @Published public var lastCaptureName: String?

    // MARK: - Uploading

    /// Sends captures to the editor's HTTP asset endpoint. Owned here rather
    /// than by the captures sheet so the sheet and the `captures upload`
    /// command share one queue, and so a transfer survives the sheet closing.
    let uploader = CaptureUploader()

    // MARK: - Guided capture

    /// Drives the guided capture flows over this session's photo and movie
    /// primitives. Owned here for the same reason as the uploader: the capture
    /// screen and the `flow` command share it. Lazy because it keeps a back
    /// reference to this session.
    private(set) lazy var flowSession = CaptureFlowSession(session: self)

    /// The live fusion of a Track Camera take. Owned here because a take's
    /// start and end start and stop it, and the `fusion` command reads it.
    let fusion = FusionSession()

    /// Whether a take fuses its depth live, and at which preset. Main thread only.
    private var fusionWanted = false
    private var fusionSettings = FusionSettings.tabletop
    /// The take's frame rate, which sets how often its depth is fused
    private var recordingFPS = 30

    /// Writes the flow's movies. Owned for the app's lifetime like the
    /// encoder; only one recording runs at a time.
    private let movieRecorder = MovieRecorder()

    // MARK: - Internal components

    private let captureController = ARCaptureController()
    private let encoder = H264Encoder()
    private let packetizer = H264RTPPacketizer()
    // Recreated on each `start(config:)` to honor the config's host/basePort.
    // Reassigned on the main thread while `handleEncodedFrame` (VideoToolbox's
    // thread) and the stats timer (`_statusQueue`) read it, so it is guarded by
    // `_stateLock` and read off-main through `currentStreamer`.
    private var videoStreamer: UDPStreamer

    /// Video streamer's current connection state. Guarded by `_stateLock`: written
    /// on the main thread in `start()`, written on the streamer's own internal queue
    /// in `onStreamerStateChange`, and read on `_statusQueue` and main in
    /// `updateConnectionStatus`. The `.failed(String)` case carries a refcounted
    /// payload, so an unsynchronized write here races retain/release, not just bits.
    private var videoStreamerState: UDPStreamerState = .connecting

    /// Whether streamer state changes should still drive `connectionStatus`.
    /// Cleared by `stop()` and set by `start()`, both under `_stateLock` so
    /// `updateConnectionStatus` can consult it from `_statusQueue` (`_running`
    /// itself is main-thread-only and cannot be read there). Without this a
    /// cancellation arriving after `stop()` republishes `.connecting` over the
    /// `.stopped` that `stop()` just set, which strands the play/pause control:
    /// `.connecting` reads as active, so the button maps to `stop()`, and
    /// `stop()` early-returns because the session is already stopped.
    private var _statusTrackingEnabled: Bool = false

    /// The current video streamer, snapshotted under `_stateLock`. Use this from any
    /// thread other than main, since `recreateStreamer` reassigns `videoStreamer`.
    private var currentStreamer: UDPStreamer {
        _stateLock.withLock { videoStreamer }
    }

    /// Serial queue for recomputing aggregate status after a streamer state change.
    private let _statusQueue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.SessionStatus")

    /// Serial queue for per-frame processing (pose send). Keeps that work off ARKit's
    /// capture-delegate thread — blocking there throttles world tracking (ARKit's
    /// "resource constraints" warning). Frames are dropped rather than queued when
    /// this is busy (see `enqueueFrame`), so at most one frame's ARKit-owned pixel
    /// buffers are retained past the delegate callback.
    private let _frameQueue = DispatchQueue(label: "com.mikanxr.mikanarstreamer.FrameProcessing", qos: .userInitiated)

    // `_framesCaptured`/`_framesEncoded`/`_encoderInitialized`/`_config` below are
    // written from at least three different threads (`_frameQueue` via
    // `processFrame`, plus the ARKit capture-delegate thread itself via
    // `enqueueFrame`; VideoToolbox's output-callback thread via
    // `handleEncodedFrame`; and `_statusQueue` via `sampleStats`/`publishStats`),
    // plus reset from the main thread in `start()`. `@unchecked Sendable` on this
    // class only silences the compiler's Sendable check — it does not make these
    // accesses safe on its own, so every access to a field below goes through
    // `_stateLock` (same pattern as `ARCaptureController`'s `stateLock`).
    //
    // OSAllocatedUnfairLock rather than a bare os_unfair_lock stored property:
    // os_unfair_lock_lock(&property) relies on inout-to-pointer conversion, which
    // is not guaranteed to yield the property's own address, so the lock taken can
    // be a temporary copy that serializes nothing.
    private let _stateLock = OSAllocatedUnfairLock()

    /// Monotonic frame counter for stats. Guarded by `_stateLock`.
    private var _framesCaptured: UInt64 = 0
    /// Monotonic encode counter for stats. Guarded by `_stateLock`.
    private var _framesEncoded: UInt64 = 0
    /// True while a frame is being processed on `_frameQueue`; drives the drop-if-busy
    /// backpressure in `enqueueFrame`. Guarded by `_stateLock`.
    private var _frameProcessingBusy: Bool = false
    /// Cumulative count of frames dropped because processing was still busy. Guarded by `_stateLock`.
    private var _framesDropped: UInt64 = 0

    /// Pending per-frame pose, keyed by frameSeq - bridges `processFrame`'s
    /// synchronous pose capture across `VTCompressionSession`'s async encode
    /// boundary to `handleEncodedFrame`, which only receives `frameSeq` back
    /// (smuggled via refcon - see `H264Encoder`). Written in `processFrame`,
    /// drained (removed) in `handleEncodedFrame` once consumed. Guarded by
    /// `_stateLock` like every other cross-thread field here.
    ///
    /// Bounded to `kMaxPendingPoses` entries via FIFO eviction (`_pendingPoseOrder`
    /// tracks insertion order) - a frame submitted to the encoder that's later
    /// dropped internally (e.g. a mid-flight session recreation on a dimension
    /// change) would otherwise leak one entry forever. `enqueueFrame`'s own
    /// drop-if-busy backpressure never reaches this table at all (it drops before
    /// `processFrame` runs), so this only guards the rarer post-submission drop.
    private var _pendingPoses: [UInt32: RTPPose] = [:]
    private var _pendingPoseOrder: [UInt32] = []
    private let kMaxPendingPoses = 30

    // MARK: - Rolling-stats sampling (owned by _statusQueue via the timer)

    /// ~2 Hz sampling interval — stats update at this cadence, never per-frame.
    private let statsInterval: TimeInterval = 0.5
    private var _statsTimer: DispatchSourceTimer?
    private var _lastStatsTime: CFTimeInterval = 0
    private var _lastFramesCaptured: UInt64 = 0
    private var _lastVideoBytes: UInt64 = 0

    /// Current streaming config (nil when stopped). Guarded by `_stateLock` — written
    /// on the main thread in `start()`, read on `_frameQueue` in `processFrame`.
    private var _config: StreamingConfig?

    /// Whether the session is currently running. Only ever read/written from the main
    /// thread (`start()`/`stop()`), so unlike the fields above this needs no lock.
    private var _running: Bool = false

    /// Whether AR capture is running, which is now independent of `_running`: the
    /// live preview keeps the camera on while streaming is stopped. Main thread
    /// only, same as `_running`.
    private var _capturing: Bool = false

    /// Capture rate to use while previewing. `start(config:)` overrides it for the
    /// duration of a session; kept here so `startCapture` before any session still
    /// picks the user's configured rate rather than the 30fps default.
    private var currentTargetFPS: Int = SettingsDefault.fps.rawValue

    // MARK: - Init

    /// - Parameters carry the *initial* streamer host/port. These are overridden by
    ///   the config passed to ``start(config:)``, so the streamers are (re)created
    ///   for the configured endpoint each time a session starts.
    public init(host: String = "127.0.0.1", basePort: UInt16 = 5004) {
        self.videoStreamer = UDPStreamer(host: host, port: basePort)

        self.stats = SessionStats(
            video: StreamerStats(packetsSent: 0, bytesSent: 0, sendErrors: 0, state: .connecting, port: basePort),
            framesCaptured: 0,
            framesEncoded: 0,
            measuredFPS: 0,
            videoBitrateBps: 0,
            framesDropped: 0,
            sendErrors: 0
        )

        setupStreamerCallbacks()
        setupDebugCommands()
    }

    // MARK: - Debug channel

    /// Register the commands `arkit send` can reach. Done once at construction
    /// rather than per session, so the editor can query a session that has not
    /// started yet and get an honest answer rather than an unknown command.
    private nonisolated func setupDebugCommands() {
        DebugChannel.shared.registerCommand("ping") { _ in ["pong"] }

        // Gates the per-frame encode-latency relay. Off by default so it cannot
        // swamp the editor's log ring; turn it on only for the span of a run.
        DebugChannel.shared.registerCommand("verbose") { argument in
            switch argument {
            case "on": DebugLog.verbose = true
            case "off": DebugLog.verbose = false
            case "": break
            default: return ["usage: verbose [on|off]"]
            }
            return ["verbose \(DebugLog.verbose ? "on" : "off")"]
        }

        DebugChannel.shared.registerCommand("stats") { [weak self] _ in
            guard let self else { return ["session released"] }
            return self.debugStatsLines()
        }

        // The live fusion of a Track Camera take, and a replay of a stored
        // capture through it to measure what a take costs the phone. A replay
        // outlasts the channel's reply timeout, so it answers at once and
        // `fusion replay` reads its progress or result afterwards.
        DebugChannel.shared.registerCommand("fusion") { [weak self] argument in
            guard let self else { return ["session released"] }
            let words = argument.split(separator: " ").map(String.init)
            let usage = ["usage: fusion [status|reset|replay [<capture> [tabletop|room]]]"]
            switch words.first ?? "" {
            case "", "status":
                return Self.fusionLines(self.fusion.worker.stats)
            case "reset":
                self.fusion.worker.reset()
                return ["fusion reset"]
            case "replay":
                guard words.count > 1 else { return FusionReplay.shared.lines }
                guard words.count <= 3 else { return usage }
                let url = CaptureStore.documentsDirectory.appendingPathComponent(words[1])
                let settings: FusionSettings = words.count == 3 && words[2] == "room" ? .room : .tabletop
                return FusionReplay.shared.start(archiveURL: url, settings: settings)
                    ? ["replay started"] : ["a replay is already running"]
            default:
                return usage
            }
        }

        // The capture modes, so an editor-side script can drive a capture
        // without a hand on the phone. The mode itself lives in UserDefaults,
        // which is what the capture screen binds to.
        DebugChannel.shared.registerCommand("mode") { argument in
            if argument.isEmpty {
                let stored = UserDefaults.standard.string(forKey: SettingsKey.captureMode) ?? ""
                let current = CaptureMode(rawValue: stored) ?? SettingsDefault.captureMode
                return ["mode \(current.rawValue)"]
            }
            guard let mode = CaptureMode(rawValue: argument) else {
                let names = CaptureMode.allCases.map(\.rawValue).joined(separator: "|")
                return ["usage: mode [\(names)]"]
            }
            UserDefaults.standard.set(mode.rawValue, forKey: SettingsKey.captureMode)
            return ["mode \(mode.rawValue)"]
        }

        // The guided flows, step by step, the way the capture screen's primary
        // button walks them. `flow advance` answers once the step's shot is on
        // disk, and once the archive is when the step was the last, so a script
        // can chain the steps without polling. The reply is the flow's state,
        // where `step none` after the last advance means the archive is written
        // and `lastCapture` names it.
        DebugChannel.shared.registerCommand("flow") { [weak self] argument in
            guard let self else { return ["session released"] }
            let words = argument.split(separator: " ").map(String.init)
            let kinds = CaptureArchiveKind.allCases.map(\.rawValue).joined(separator: "|")
            let usage = ["usage: flow [state|start <\(kinds)>|advance|cancel]"]

            switch words.first ?? "" {
            case "", "state":
                guard words.count <= 1 else { return usage }
                return Self.runOnMain(timeout: 2) { finish in
                    finish(self.debugFlowLines())
                }

            case "start":
                guard words.count == 2, let kind = CaptureArchiveKind(rawValue: words[1]) else {
                    return ["usage: flow start <\(kinds)>"]
                }
                return Self.runOnMain(timeout: 5) { finish in
                    let settings = Self.storedRecordingSettings()
                    if self.flowSession.start(kind: kind, bitrate: settings.bitrate, fps: settings.fps) {
                        finish(self.debugFlowLines())
                    } else {
                        finish(["error could not start the flow"] + self.debugFlowLines())
                    }
                }

            case "advance":
                guard words.count == 1 else { return usage }
                return Self.runOnMain(timeout: 30) { finish in
                    let accepted = self.flowSession.advance { outcome in
                        switch outcome {
                        case .success:
                            finish(self.debugFlowLines())
                        case .failure(let error):
                            finish(["error \(error.localizedDescription)"] + self.debugFlowLines())
                        }
                    }
                    if !accepted {
                        finish(["error nothing to advance"] + self.debugFlowLines())
                    }
                }

            case "cancel":
                guard words.count == 1 else { return usage }
                return Self.runOnMain(timeout: 5) { finish in
                    finish(self.flowSession.cancel() ? ["cancelled"] : ["error no flow running"])
                }

            default:
                return usage
            }
        }

        // Browsing and pushing what is already on disk, so an editor-side script
        // can pull a take it just asked for without a cable. The upload runs on
        // the session's own uploader, which is also what the captures sheet
        // shows, and reports its outcome through DebugLog rather than the reply:
        // a multi-megabyte transfer outlives the command's timeout.
        DebugChannel.shared.registerCommand("captures") { [weak self] argument in
            guard let self else { return ["session released"] }
            let words = argument.split(separator: " ").map(String.init)
            let usage = ["usage: captures [list|upload <name>|delete <name>]"]

            switch words.first ?? "" {
            case "", "list":
                guard words.count <= 1 else { return usage }
                let captures = CaptureStore.listCaptures()
                guard !captures.isEmpty else { return ["none"] }
                return captures.map { capture in
                    "\(capture.name) \(capture.kind.rawValue) \(capture.byteCount) "
                        + "\(capture.hasDepth ? "depth" : "-") "
                        + "\(capture.isInterrupted ? "interrupted" : "-")"
                }

            case "upload":
                guard words.count == 2 else { return ["usage: captures upload <name>"] }
                let name = words[1]
                guard let capture = CaptureStore.listCaptures().first(where: { $0.name == name }) else {
                    return ["error no capture named \(name)"]
                }
                let destination = Self.storedUploadDestination()
                Task { @MainActor in
                    self.uploader.upload([capture], host: destination.host, port: destination.port)
                }
                return ["queued \(name)"]

            case "delete":
                guard words.count == 2 else { return ["usage: captures delete <name>"] }
                let name = words[1]
                guard let capture = CaptureStore.listCaptures().first(where: { $0.name == name }) else {
                    return ["error no capture named \(name)"]
                }
                do {
                    try CaptureStore.delete(capture)
                    return ["deleted \(name)"]
                } catch {
                    return ["error \(error.localizedDescription)"]
                }

            default:
                return usage
            }
        }
    }

    /// The flow's state as flat lines, for `flow`.
    @MainActor
    private func debugFlowLines() -> [String] {
        let state = flowSession.state
        var lines = [
            "kind \(state.kind?.rawValue ?? "none")",
            "step \(state.step?.rawValue ?? "none")",
            "busy \(state.isBusy)",
            "interrupted \(state.interrupted)",
            "depth \(captureController.isSceneDepthActive ? "on" : "off")",
            "lastCapture \(lastCaptureName ?? "none")"
        ]
        if let notice = state.notice {
            lines.append("notice \(notice)")
        }
        return lines
    }

    /// Where a command-driven upload goes: the same host the stream and the
    /// debug channel use, on the editor's HTTP port.
    private static func storedUploadDestination() -> (host: String, port: Int) {
        let defaults = UserDefaults.standard
        let host = defaults.string(forKey: SettingsKey.host) ?? SettingsDefault.host
        let storedPort = defaults.integer(forKey: SettingsKey.uploadPort)
        return (host, storedPort > 0 ? storedPort : SettingsDefault.uploadPort)
    }

    /// The bitrate and frame rate the settings screen persisted, for a recording
    /// started from the debug channel where no view is around to supply them.
    private static func storedRecordingSettings() -> (bitrate: Int, fps: Int) {
        let defaults = UserDefaults.standard
        let bitrate = BitratePreset(rawValue: defaults.string(forKey: SettingsKey.bitrate) ?? "")
            ?? SettingsDefault.bitrate
        let fps = TargetFPS(rawValue: defaults.integer(forKey: SettingsKey.fps)) ?? SettingsDefault.fps
        return (bitrate.bitsPerSecond(forFPS: fps.rawValue), fps.rawValue)
    }

    /// Run a capture action on the main actor and block the channel's queue for
    /// its reply, the same shape as `ScreenCapture`: the command handler has to
    /// answer synchronously, the session's state is main-thread-only, and the
    /// timeout keeps a wedged main thread from taking the editor's command down
    /// with it.
    private static func runOnMain(
        timeout: TimeInterval,
        _ body: @escaping @MainActor @Sendable (@escaping @Sendable ([String]) -> Void) -> Void
    ) -> [String] {
        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)

        Task { @MainActor in
            body { lines in
                box.value = lines
                done.signal()
            }
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            return ["error capture timed out"]
        }
        return box.value
    }

    /// Carries a reply back from the main actor. Unchecked because the
    /// semaphore, not the type, orders the one write before the one read.
    private final class ReplyBox: @unchecked Sendable {
        var value: [String] = ["error capture produced no result"]
    }

    // MARK: - Recording and photo capture

    /// The ARKit world origin every capture of this app run is recorded in.
    public var captureSessionId: String { captureController.sessionId }

    /// Whether this device can record the LiDAR depth track.
    public var supportsSceneDepth: Bool { ARCaptureController.supportsSceneDepth }

    /// Watch every camera pose ARKit delivers, ahead of the frame-rate gate,
    /// with whether tracking is limited. Called on ARKit's thread. The flow's
    /// motion detector is the consumer; nil stops watching.
    func setPoseObserver(_ observer: (@Sendable (simd_float4x4, Bool) -> Void)?) {
        captureController.onPoseObserved = observer
    }

    /// Whether the takes that record depth fuse it live, and at which
    /// preset. Applies to a take in progress at once, where a change starts
    /// the volume over.
    func setFusion(_ enabled: Bool, settings: FusionSettings) {
        let changed = enabled != fusionWanted || settings != fusionSettings
        fusionWanted = enabled
        fusionSettings = settings
        if changed, case .recording = recordingState {
            setFusionActive(enabled && captureController.isSceneDepthActive)
        }
    }

    /// Fuse the depth the take records, or stop and empty the volume. Every
    /// third frame of the take, as the editor fuses it.
    private func setFusionActive(_ active: Bool) {
        fusion.worker.configure(active: active, settings: fusionSettings)
        if active {
            let worker = fusion.worker
            captureController.depthObserveInterval = 3.0 / Double(max(recordingFPS, 1))
            captureController.onDepthObserved = { observation in worker.submit(observation) }
        } else {
            captureController.onDepthObserved = nil
        }
    }

    /// Record captured frames to `url`, with the pose track and, when asked,
    /// the depth tracks beside it. Streaming and recording are exclusive
    /// consumers of the capture frames, so an active stream is stopped first.
    @discardableResult
    func startRecording(to url: URL, sessionId: String, bitrate: Int, fps: Int, recordDepth: Bool) -> Bool {
        guard case .idle = recordingState else { return false }

        if _running {
            stop()
        }

        // One configuration run covers the frame rate and the depth semantics:
        // ARKit pins both when the session runs, so a change to either means
        // re-running it. Depth is asked for during a take only. The LiDAR
        // costs power, and streaming has no use for it.
        currentTargetFPS = fps
        captureController.targetFPS = Double(fps)
        captureController.sceneDepthEnabled = recordDepth
        _capturing = true
        captureController.start()

        let resolution = captureController.imageResolution
        do {
            try movieRecorder.start(
                url: url,
                width: Int(resolution.width),
                height: Int(resolution.height),
                fps: fps,
                bitrate: bitrate,
                sessionId: sessionId,
                recordDepth: captureController.isSceneDepthActive
            )
        } catch {
            captureController.sceneDepthEnabled = false
            captureController.start()
            DebugLog.warning("StreamingSession", "Could not start recording: \(error.localizedDescription)")
            return false
        }

        captureController.onFrameCaptured = { [weak self] frame in
            self?.movieRecorder.append(frame)
        }
        // The take's mesh is fused from what the take itself sees
        recordingFPS = fps
        setFusionActive(fusionWanted && captureController.isSceneDepthActive)
        recordingState = .recording(since: Date())
        CaptureSounds.play(.recordStart)
        return true
    }

    /// Finish the recording. The completion runs on the main actor once the
    /// file and its tracks are on disk.
    func stopRecording(
        completion: (@MainActor @Sendable (Result<MovieRecordingResult, Error>) -> Void)? = nil
    ) {
        guard case .recording = recordingState else {
            Task { @MainActor in completion?(.failure(MovieRecorderError.notRecording)) }
            return
        }

        captureController.onFrameCaptured = { _ in }
        // The take's mesh goes with the take
        setFusionActive(false)
        recordingState = .finishing
        CaptureSounds.play(.recordStop)

        movieRecorder.finish { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.recordingState = .idle
                // Hand the LiDAR back now that the take is on disk. The
                // re-run keeps the tracking map, so the next take's poses
                // share this one's world origin.
                if self.captureController.sceneDepthEnabled {
                    self.captureController.sceneDepthEnabled = false
                    if self._capturing {
                        self.captureController.start()
                    }
                }
                completion?(result)
            }
        }
    }

    /// Write the next captured frame as a JPEG at `url` with a one-frame pose
    /// track beside it. The completion runs on the main actor.
    func capturePhoto(
        to url: URL,
        sessionId: String,
        completion: @escaping @MainActor @Sendable (Result<PhotoCaptureResult, Error>) -> Void
    ) {
        guard case .idle = recordingState else {
            Task { @MainActor in completion(.failure(MovieRecorderError.alreadyRecording)) }
            return
        }

        if _running {
            stop()
        }
        startCapture()

        // The first frame wins; later ones are ignored until the consumer is
        // re-pointed, which happens on the main actor after the write
        let taken = OSAllocatedUnfairLock(initialState: false)
        captureController.onFrameCaptured = { [weak self] frame in
            let isFirst = taken.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard isFirst, let self else { return }

            CaptureSounds.play(.shutter)

            // A JPEG encode is too slow for ARKit's delegate thread
            self._frameQueue.async {
                let result = Result { try PhotoCapture.write(frame, to: url, sessionId: sessionId) }
                Task { @MainActor in
                    self.captureController.onFrameCaptured = { _ in }
                    completion(result)
                }
            }
        }
    }

    private static func fusionLines(_ stats: FusionStats) -> [String] {
        [
            "active \(stats.active ? "on" : "off")",
            "frames \(stats.framesIntegrated)",
            "dropped \(stats.dropped)",
            "blocks \(stats.blocks)",
            "megabytes \(stats.blocks * FusionVolume.blockVoxels * 8 / 1_000_000)",
            "regions \(stats.regions)",
            "triangles \(stats.triangles)",
            "integrateMs \(String(format: "%.1f", stats.lastIntegrateMs))",
            "copyMs \(String(format: "%.1f", stats.lastCopyMs))",
            "extractMs \(String(format: "%.1f", stats.lastExtractMs))"
        ]
    }

    /// One line per stat, matching the automation server's habit of replying in
    /// flat "name value" lines that a script can split without parsing.
    private func debugStatsLines() -> [String] {
        let (framesCaptured, framesEncoded, framesDropped) = _stateLock.withLock {
            (_framesCaptured, _framesEncoded, _framesDropped)
        }

        let streamer = currentStreamer

        return [
            "running \(_running)",
            "framesCaptured \(framesCaptured)",
            "framesEncoded \(framesEncoded)",
            "framesDropped \(framesDropped)",
            "depthFramesWritten \(movieRecorder.depthFramesWritten)",
            "packetsSent \(streamer.packetsSent)",
            "bytesSent \(streamer.bytesSent)",
            "sendErrors \(streamer.sendErrors)",
            "queueDelayMaxMs \(String(format: "%.1f", streamer.maxQueueDelayMs))",
            "queueDelayMeanMs \(String(format: "%.2f", streamer.meanQueueDelayMs))"
        ]
    }

    // MARK: - Public API

    /// Start (or restart) a streaming session with the given configuration.
    public func start(config: StreamingConfig) {
        guard !_running else {
            print("[StreamingSession] Session already running — ignoring duplicate start()")
            return
        }

        // Streaming takes over the capture frames, so a recording in progress is
        // finished first rather than starved of frames
        if case .recording = recordingState {
            stopRecording()
        }

        _running = true

        _stateLock.withLock {
            _config = config
            _framesCaptured = 0
            _framesEncoded = 0
            _frameProcessingBusy = false
            _framesDropped = 0
            _pendingPoses.removeAll()
            _pendingPoseOrder.removeAll()
            // The encoder session is torn down on stop(); force it to be recreated on
            // the first frame of this session so stop()/start() can be cycled repeatedly.
            _encoderInitialized = false
            videoStreamerState = .connecting
            _statusTrackingEnabled = true
        }

        // (Re)create the UDP streamer for this session's configured endpoint.
        recreateStreamer(host: config.host, basePort: config.basePort)

        // The debug channel is pointed at the host by connectDebugChannel, which
        // the video view calls as soon as it has one. Starting it here as well
        // would mean the editor could only reach a phone that was already
        // streaming, which is the opposite of when diagnostics are wanted.
        currentTargetFPS = config.fps
        captureController.targetFPS = Double(config.fps)

        // The encoder session itself is created lazily on the first frame, once the
        // pixel dimensions are known (see processFrame) - only the output callback is
        // wired here. This pairs with stop()'s unwiring, so it belongs in start()
        // rather than init(): a stop()/start() cycle depends on it being re-armed.
        encoder.onEncodedFrame = { [weak self] encoded in
            self?.handleEncodedFrame(encoded)
        }

        // Start the video UDP connection.
        videoStreamer.start()

        // Wire the frame-captured callback. This runs on ARKit's capture-delegate
        // thread, so it only hands off to `_frameQueue` and returns immediately.
        captureController.onFrameCaptured = { [weak self] frame in
            self?.enqueueFrame(frame)
        }

        // Capture is not started here. It follows the live preview's lifetime
        // rather than the session's (see startCapture), because the video view
        // shows a feed before anything is connected. Streaming attaches and
        // detaches the consumer above; the camera keeps running either way.
        // Re-run the config so the format matches this session's frame rate,
        // which selectVideoFormat pins when the session runs.
        if _capturing {
            captureController.start()
        }

        startStatsTimer()
        updateConnectionStatus()
    }

    // MARK: - Capture lifetime

    /// Start AR capture independently of streaming, so the live preview has
    /// frames before a connection exists. Safe to call repeatedly.
    public func startCapture() {
        guard !_capturing else { return }
        _capturing = true
        captureController.targetFPS = Double(currentTargetFPS)
        captureController.start()
    }

    /// Stop AR capture. Streaming, if running, is stopped first: it has nothing
    /// to encode without frames, and leaving it running would report a healthy
    /// session that silently delivers nothing.
    public func stopCapture() {
        guard _capturing else { return }
        // A flow in progress packs its recording or drops its half-taken shots
        // before the camera pauses, so backgrounding the app leaves a complete
        // archive or nothing, never a truncated take
        MainActor.assumeIsolated { flowSession.captureWillStop() }
        if case .recording = recordingState {
            stopRecording()
        }
        if _running {
            stop()
        }
        _capturing = false
        captureController.stop()
    }

    /// Apply a capture frame rate while previewing but not streaming. ARKit pins
    /// a capture format when the session runs (`selectVideoFormat`), so a change
    /// only takes effect by re-running the configuration.
    public func updatePreviewFPS(_ fps: Int) {
        currentTargetFPS = fps
        guard _capturing, !_running else { return }
        captureController.targetFPS = Double(fps)
        captureController.start()
    }

    /// Stop the streaming session. Drains in-flight work and resets state.
    public func stop() {
        guard _running else { return }
        _running = false

        stopStatsTimer()

        // Detach the consumer but leave capture running: the live preview owns
        // the camera's lifetime now (see startCapture), and tearing the session
        // down here would blank the view every time streaming is paused.
        captureController.onFrameCaptured = { _ in }

        // Flush and tear down the encoder — delivers any in-flight frames before
        // the session is invalidated.
        encoder.flush()
        encoder.stop()
        encoder.onEncodedFrame = { _ in }

        // Stop letting the streamer drive the published status before cancelling
        // it, so the cancellation this triggers cannot land as a `.connecting`
        // after the `.stopped` set below. Unwiring the callback as well means a
        // cancelled streamer stops reporting at all rather than racing the flag.
        _stateLock.withLock { _statusTrackingEnabled = false }
        videoStreamer.stateChanged = nil

        // Cancel the UDP connection.
        videoStreamer.stop()

        // The debug channel is deliberately left connected. Keeping it up across
        // a stop lets the editor still query a stopped session and still receive
        // diagnostics, which is exactly when they are wanted; it only shuts down
        // with the app.

        _stateLock.withLock {
            _pendingPoses.removeAll()
            _pendingPoseOrder.removeAll()
        }

        connectionStatus = .stopped
    }

    /// Return the underlying ARSession for overlay views.
    public func arSession() -> ARSession {
        captureController.session()
    }

    /// Camera image dimensions in the sensor's own landscape orientation, for a
    /// preview that wants to match the feed's shape rather than the screen's.
    public var previewImageResolution: CGSize {
        captureController.imageResolution
    }

    /// Point the debug channel at the editor. Independent of streaming so the
    /// editor can reach a phone that is previewing but not connected, which is a
    /// normal state now and the one where diagnostics are most useful. Retrying
    /// against a disabled listener is the expected case and stays quiet.
    public func connectDebugChannel(host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        DebugChannel.shared.start(host: trimmed)
    }

    // MARK: - Stats sampling (2 Hz)

    /// Begin periodic (~2 Hz) stats sampling on `_statusQueue`.
    private func startStatsTimer() {
        stopStatsTimer()

        _lastFramesCaptured = _stateLock.withLock { _framesCaptured }

        _lastStatsTime = CACurrentMediaTime()
        _lastVideoBytes = currentStreamer.bytesSent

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

        let framesNow = _stateLock.withLock { _framesCaptured }
        let videoBytesNow = currentStreamer.bytesSent

        let fps = Double(framesNow &- _lastFramesCaptured) / dt
        let bitrate = Double(videoBytesNow &- _lastVideoBytes) * 8.0 / dt

        _lastStatsTime = now
        _lastFramesCaptured = framesNow
        _lastVideoBytes = videoBytesNow

        publishStats(measuredFPS: fps, videoBitrateBps: bitrate)
    }

    /// Build a `SessionStats` snapshot from current counters and publish on main.
    private func publishStats(measuredFPS: Double, videoBitrateBps: Double) {
        let streamer = currentStreamer
        let videoErrors = streamer.sendErrors

        let (framesCaptured, framesEncoded, framesDropped) = _stateLock.withLock {
            (_framesCaptured, _framesEncoded, _framesDropped)
        }

        let newStats = SessionStats(
            video: StreamerStats(
                packetsSent: streamer.packetsSent,
                bytesSent: streamer.bytesSent,
                sendErrors: videoErrors,
                state: streamer.state,
                port: streamer.port
            ),
            framesCaptured: framesCaptured,
            framesEncoded: framesEncoded,
            measuredFPS: measuredFPS,
            videoBitrateBps: videoBitrateBps,
            framesDropped: framesDropped,
            sendErrors: videoErrors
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
        let wasBusy = _stateLock.withLock { () -> Bool in
            if _frameProcessingBusy {
                _framesDropped &+= 1
                return true
            }
            _frameProcessingBusy = true
            return false
        }
        guard !wasBusy else { return }

        _frameQueue.async { [weak self] in
            guard let self else { return }
            self.processFrame(frame)
            self._stateLock.withLock { self._frameProcessingBusy = false }
        }
    }

    /// Processes one throttled frame: encode submit, pose send.
    /// Runs on `_frameQueue` (never the ARKit capture thread) via `enqueueFrame`.
    private func processFrame(_ frame: CapturedFrame) {
        let (config, needsEncoderInit) = _stateLock.withLock { () -> (StreamingConfig?, Bool) in
            _framesCaptured &+= 1
            let config = _config
            let needsInit = config != nil && !_encoderInitialized
            if needsInit {
                _encoderInitialized = true
            }
            return (config, needsInit)
        }

        guard let config else { return }

        // Lazily create the encoder session on first frame (we need pixel dimensions).
        if needsEncoderInit {
            let width = CVPixelBufferGetWidth(frame.colorPixelBuffer)
            let height = CVPixelBufferGetHeight(frame.colorPixelBuffer)
            encoder.start(width: width, height: height, bitrate: config.bitrate, fps: config.fps)
        }

        // --- Stash this frame's pose for handleEncodedFrame to attach to the
        // outgoing RTP packets - VTCompressionSession's refcon boundary only
        // carries frameSeq through, not the pose itself (see H264Encoder). Must
        // happen before encoder.encode(frame:) so the entry exists by the time
        // the (possibly very fast) encoder callback fires. ---
        let pose = RTPPose(transform: frame.transform, intrinsics: frame.intrinsics, imageResolution: frame.imageResolution)
        // Read frameSeq out of `frame` before taking the lock, so the locked region
        // is a couple of collection writes and nothing else.
        let frameSeq = frame.frameSeq
        _stateLock.withLock {
            _pendingPoses[frameSeq] = pose
            _pendingPoseOrder.append(frameSeq)
            if _pendingPoseOrder.count > kMaxPendingPoses {
                let evicted = _pendingPoseOrder.removeFirst()
                _pendingPoses.removeValue(forKey: evicted)
            }
        }

        // --- Video channel: submit to H264 encoder. Pose (stashed above) is
        // embedded directly into this frame's outgoing RTP packets once encoding
        // completes - see handleEncodedFrame. ---
        encoder.encode(frame: frame)
    }

    // MARK: - Encoded frame handling

    /// Called by VideoToolbox on its own internal thread, not on the encoder's queue.
    /// Extracts NAL units, packetizes them into RFC 6184 RTP packets,
    /// and sends each packet via the video UDP streamer.
    private func handleEncodedFrame(_ encoded: EncodedFrame) {
        let frameSeq = encoded.frameSeq
        let pose = _stateLock.withLock { () -> RTPPose? in
            _framesEncoded &+= 1
            let recorded = _pendingPoses.removeValue(forKey: frameSeq)
            if recorded != nil, let index = _pendingPoseOrder.firstIndex(of: frameSeq) {
                _pendingPoseOrder.remove(at: index)
            }
            return recorded
        }

        // Send-path timing for the once-per-keyframe stall investigation. The wire
        // shows the phone pausing ~60ms around each keyframe while encode timing
        // stays even, so the question is what happens between the encoder handing
        // this frame over and its packets reaching the socket. enqueueMs is only
        // the cost of queueing onto the streamer serial queue; the wait for a send
        // to actually issue shows up in that streamer queue-delay statistics.
        let handleStart = CACurrentMediaTime()
        let sinceLastFrameMs = _lastHandleEncodedTime > 0 ? (handleStart - _lastHandleEncodedTime) * 1000.0 : 0
        _lastHandleEncodedTime = handleStart

        let streamer = currentStreamer
        let rtpPackets = packetizer.packetize(encoded, pose: pose)
        let packetizeMs = (CACurrentMediaTime() - handleStart) * 1000.0

        let sendStart = CACurrentMediaTime()
        for rtpPacket in rtpPackets {
            streamer.send(rtpPacket)
        }
        let enqueueMs = (CACurrentMediaTime() - sendStart) * 1000.0

        DebugLog.verboseTrace(
            "StreamingSession",
            "frameSeq=\(frameSeq) key=\(encoded.isKeyFrame) packets=\(rtpPackets.count) "
                + "sinceLastMs=\(String(format: "%.1f", sinceLastFrameMs)) "
                + "packetizeMs=\(String(format: "%.1f", packetizeMs)) "
                + "enqueueMs=\(String(format: "%.1f", enqueueMs)) "
                + "qDelayMaxMs=\(String(format: "%.1f", streamer.maxQueueDelayMs)) "
                + "qDelayMeanMs=\(String(format: "%.2f", streamer.meanQueueDelayMs))")
        // Stats are published by the 2 Hz timer, not per encoded frame.
    }

    // MARK: - Encoder initialization tracking

    /// Whether the encoder session has been created (lazy init on first frame).
    /// Guarded by `_stateLock` — written on the main thread in `start()`, read/written
    /// on `_frameQueue` in `processFrame`.
    private var _encoderInitialized: Bool = false

    /// When handleEncodedFrame last ran, for the send-path timing diagnostic.
    /// Only touched on VideoToolbox's output-callback thread.
    private var _lastHandleEncodedTime: CFTimeInterval = 0

    // MARK: - Streamer lifecycle

    /// Tear down and recreate the video UDP streamer bound to the given endpoint,
    /// then re-wire its state-change callback. Called from ``start(config:)`` so
    /// the config's `host`/`basePort` take effect (the streamer can't be re-pointed in place).
    private func recreateStreamer(host: String, basePort: UInt16) {
        // Detach before cancelling: the outgoing streamer reports its cancellation
        // asynchronously, and that late callback would otherwise write the dead
        // streamer's state over the replacement's, leaving a healthy new session
        // reading as still connecting.
        videoStreamer.stateChanged = nil
        videoStreamer.stop()

        // Written under the lock so the off-main readers going through
        // `currentStreamer` never observe a torn or stale reference.
        let replacement = UDPStreamer(host: host, port: basePort)
        _stateLock.withLock { videoStreamer = replacement }

        setupStreamerCallbacks()
    }

    // MARK: - Streamer state tracking

    /// Wire up the state-change callback (called from init).
    private nonisolated func setupStreamerCallbacks() {
        videoStreamer.stateChanged = { [weak self] state in
            self?.onStreamerStateChange(state: state)
        }
    }

    /// Invoked on the video streamer's internal queue when its state changes.
    private func onStreamerStateChange(state: UDPStreamerState) {
        _stateLock.withLock { videoStreamerState = state }
        _statusQueue.async { [weak self] in
            self?.updateConnectionStatus()
        }
    }

    /// Recompute aggregate status from the video streamer's state. Called on
    /// `_statusQueue`, and directly on the main thread from `start()`.
    private func updateConnectionStatus() {
        let (state, tracking) = _stateLock.withLock { (videoStreamerState, _statusTrackingEnabled) }

        // No session means no connection to describe. Reporting the streamer's own
        // state here regardless is what let a post-stop cancellation surface as
        // `.connecting`.
        guard tracking else {
            publishStatus(.stopped)
            return
        }

        if case .failed(let msg) = state {
            publishStatus(.failed(msg))
            return
        }

        if state == .ready {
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
