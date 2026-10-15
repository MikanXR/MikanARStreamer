import Combine
import Foundation
import os
import simd

/// What the capture screen shows of a flow in progress.
struct CaptureFlowState: Equatable, Sendable {
    var kind: CaptureArchiveKind?
    var step: CaptureFlowStep?
    /// A shot is being written or the archive packed, so the primary action waits.
    var isBusy = false
    /// Why the flow restarted or stopped early, shown until the next action.
    var notice: String?
    /// The still camera recording was stopped because the camera moved.
    var interrupted = false

    var isActive: Bool { kind != nil }
}

/// Drives a guided capture: the steps of ``CaptureFlow`` for the chosen kind,
/// each shot written into a working directory `Documents/<take>.capture/`,
/// and the archive packed beside it when the flow completes. Recording cannot
/// write into the archive directly, since `AVAssetWriter` needs a file of its
/// own and a member's size must be known before its header, so the working
/// directory is where the members land first. It is removed after packing,
/// and on cancel.
///
/// The stationary kinds watch the camera's pose against the marker image's.
/// A Still Photo whose camera moves before the plate restarts at the marker
/// image; a Still Camera whose camera moves while recording stops and packs
/// what it has, flagged `interrupted`. Depth is recorded only for a Track
/// Camera movie.
///
/// Main-actor confined, like the uploader. The session it drives owns it.
@MainActor
final class CaptureFlowSession: ObservableObject {
    @Published private(set) var state = CaptureFlowState()

    typealias StepCompletion = @MainActor @Sendable (Result<Void, Error>) -> Void

    private unowned let session: StreamingSession
    private var flow = CaptureFlow()
    private var workingDirectory: URL?
    private var takeName = ""
    private var sessionId = ""
    private var bitrate = 0
    private var fps = 30
    /// Answers the `advance` in progress once its step's result is on disk.
    private var stepCompletion: StepCompletion?

    /// The motion detector and whether it has already reported, read on
    /// ARKit's thread by the pose observer.
    private struct MotionWatch: Sendable {
        var detector = CameraMotionDetector()
        var reported = false
    }
    private let motion = OSAllocatedUnfairLock(initialState: MotionWatch())

    nonisolated init(session: StreamingSession) {
        self.session = session
    }

    /// Where a take's working directory sits while its flow runs.
    nonisolated static func workingDirectory(forTake takeName: String,
                                             in documents: URL = CaptureStore.documentsDirectory) -> URL {
        documents.appendingPathComponent(takeName).appendingPathExtension(LegacyCapturePacker.workingDirectoryExtension)
    }

    // MARK: - Actions

    /// Begin a flow. `bitrate` and `fps` are for the movie step.
    @discardableResult
    func start(kind: CaptureArchiveKind, bitrate: Int, fps: Int) -> Bool {
        guard !flow.isActive, flow.start(kind) else { return false }

        self.bitrate = bitrate
        self.fps = fps
        takeName = CaptureStore.makeTakeName()
        sessionId = session.captureSessionId
        let directory = Self.workingDirectory(forTake: takeName)
        try? FileManager.default.removeItem(at: directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            flow.cancel()
            DebugLog.warning("CaptureFlow", "Could not create \(directory.lastPathComponent): \(error.localizedDescription)")
            return false
        }
        workingDirectory = directory
        motion.withLock { $0 = MotionWatch() }
        state = CaptureFlowState(kind: kind, step: flow.step)
        session.startCapture()
        return true
    }

    /// The current step's primary action: take the marker image, take the
    /// plate, start recording, or stop. Refused while a shot is being written.
    /// The completion runs once the step's result is on disk, and when the
    /// step was the last, once the archive is.
    @discardableResult
    func advance(completion: StepCompletion? = nil) -> Bool {
        guard let step = flow.step, !state.isBusy, stepCompletion == nil else { return false }
        state.notice = nil

        switch step {
        case .markerImage:
            stepCompletion = completion
            takePhoto(role: .markerImage) { [weak self] photo in
                // Every later frame of a still kind is measured against this pose
                guard let self, self.flow.kind != .trackcamera else { return }
                self.motion.withLock {
                    $0.detector.setReference(photo.transform)
                    $0.reported = false
                }
                self.watchMotion(true)
            }
            return true

        case .plateImage:
            stepCompletion = completion
            takePhoto(role: .plateImage) { _ in }
            return true

        case .readyToRecord:
            guard let directory = workingDirectory, let kind = flow.kind else { return false }
            let movieURL = directory.appendingPathComponent("movie.mp4")
            let depth = kind == .trackcamera && session.supportsSceneDepth
            guard session.startRecording(to: movieURL, sessionId: sessionId, bitrate: bitrate, fps: fps, recordDepth: depth) else {
                state.notice = "Could not start recording."
                return false
            }
            flow.advance()
            state.step = flow.step
            completion?(.success(()))
            return true

        case .recording:
            stepCompletion = completion
            stopRecordingAndPack()
            return true

        case .packing:
            return false
        }
    }

    /// Drop the flow and its working directory.
    @discardableResult
    func cancel() -> Bool {
        guard flow.isActive else { return false }
        watchMotion(false)
        if case .recording = session.recordingState {
            session.stopRecording { [weak self] _ in self?.removeWorkingDirectory() }
        } else {
            removeWorkingDirectory()
        }
        flow.cancel()
        finishStep(.failure(CancellationError()))
        state = CaptureFlowState()
        return true
    }

    /// Put away a notice left by a flow that ended early.
    func clearNotice() {
        state.notice = nil
    }

    /// The camera is about to pause, because the app is leaving the screen. A
    /// recording is stopped and packed so the take survives, and a flow
    /// between its shots is dropped: the marker image it took describes a
    /// camera that is about to be put down.
    func captureWillStop() {
        guard flow.isActive else { return }
        if flow.step == .recording, case .recording = session.recordingState {
            stopRecordingAndPack()
        } else if flow.step != .packing {
            cancel()
        }
    }

    // MARK: - Shots

    private func takePhoto(role: CaptureMemberRole, onSuccess: @escaping @MainActor @Sendable (PhotoCaptureResult) -> Void) {
        guard let directory = workingDirectory else { return }
        let url = directory.appendingPathComponent(role == .markerImage ? "marker.jpg" : "plate.jpg")
        state.isBusy = true
        session.capturePhoto(to: url, sessionId: sessionId) { [weak self] result in
            guard let self else { return }
            self.state.isBusy = false
            switch result {
            case .success(let photo):
                onSuccess(photo)
                self.flow.advance()
                self.state.step = self.flow.step
                if self.flow.step == .packing {
                    self.pack()
                } else {
                    self.finishStep(.success(()))
                }
            case .failure(let error):
                self.state.notice = "Photo failed: \(error.localizedDescription)"
                self.finishStep(.failure(error))
            }
        }
    }

    private func stopRecordingAndPack() {
        guard case .recording = session.recordingState else { return }
        watchMotion(false)
        state.isBusy = true
        session.stopRecording { [weak self] result in
            guard let self else { return }
            self.state.isBusy = false
            switch result {
            case .success:
                self.flow.advance()
                self.state.step = self.flow.step
                self.pack()
            case .failure(let error):
                // The movie is gone, the marker image stays: back to the
                // record step for another try
                self.state.notice = "Recording failed: \(error.localizedDescription)"
                self.rewindToRecord()
                self.finishStep(.failure(error))
            }
        }
    }

    private func rewindToRecord() {
        flow.restart()
        while let step = flow.step, step != .readyToRecord, step != .packing {
            flow.advance()
        }
        state.step = flow.step
    }

    private func finishStep(_ outcome: Result<Void, Error>) {
        guard let completion = stepCompletion else { return }
        stepCompletion = nil
        completion(outcome)
    }

    // MARK: - Motion

    private func watchMotion(_ on: Bool) {
        guard on else {
            session.setPoseObserver(nil)
            return
        }
        let motion = self.motion
        session.setPoseObserver { [weak self] transform, trackingLimited in
            let moved = motion.withLock { watch -> Bool in
                guard !watch.reported, watch.detector.hasMoved(transform, trackingLimited: trackingLimited) else {
                    return false
                }
                watch.reported = true
                return true
            }
            if moved {
                Task { @MainActor in self?.cameraMoved() }
            }
        }
    }

    private func cameraMoved() {
        guard let step = flow.step, let kind = flow.kind, kind != .trackcamera else { return }
        switch step {
        case .plateImage, .readyToRecord:
            // Between the shots: the marker image no longer describes this camera.
            // A plate still being written is left to land, and the watch re-arms
            // so the move is reported again once it has.
            guard !state.isBusy else {
                motion.withLock { $0.reported = false }
                return
            }
            removeFiles(named: ["marker.jpg", "marker.pose.json", "plate.jpg", "plate.pose.json"])
            flow.restart()
            motion.withLock { $0 = MotionWatch() }
            watchMotion(false)
            state.step = flow.step
            state.notice = "The camera moved. Take the marker image again."
            DebugLog.info("CaptureFlow", "Camera moved before the plate, restarting \(takeName)")

        case .recording:
            state.interrupted = true
            state.notice = "The camera moved. The recording was stopped."
            DebugLog.info("CaptureFlow", "Camera moved while recording, stopping \(takeName)")
            stopRecordingAndPack()

        default:
            break
        }
    }

    // MARK: - Packing

    private func pack() {
        guard let directory = workingDirectory, let kind = flow.kind else { return }
        state.isBusy = true
        var manifest = CaptureManifest(kind: kind, sessionId: sessionId, createdUtc: CaptureManifest.makeCreatedUtc())
        manifest.interrupted = state.interrupted
        let archiveURL = CaptureStore.documentsDirectory.appendingPathComponent(takeName).appendingPathExtension(kind.fileExtension)
        let members = Self.memberFiles(in: directory, kind: kind)
        let finalManifest = manifest

        // The write runs off the main actor; only Sendable values cross into it
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                Result { try CaptureArchiveWriter.write(to: archiveURL, manifest: finalManifest, memberFiles: members) }
            }.value
            finishPacking(outcome, archiveURL: archiveURL)
        }
    }

    private func finishPacking(_ outcome: Result<Void, Error>, archiveURL: URL) {
        state.isBusy = false
        switch outcome {
        case .success:
            removeWorkingDirectory()
            session.lastCaptureName = archiveURL.lastPathComponent
            DebugLog.info("CaptureFlow", "Packed \(archiveURL.lastPathComponent)")
            flow.complete()
            state = CaptureFlowState()
        case .failure(let error):
            // The working directory stays for the operator to decide on
            DebugLog.warning("CaptureFlow", "Packing \(takeName) failed: \(error.localizedDescription)")
            state.notice = "Packing failed: \(error.localizedDescription)"
            flow.complete()
            state.kind = nil
            state.step = nil
        }
        finishStep(outcome)
    }

    /// The working directory's files by role, for the kind. A stillcamera's
    /// movie carries no pose track in the archive, and only a trackcamera
    /// carries depth.
    nonisolated static func memberFiles(in directory: URL, kind: CaptureArchiveKind) -> [CaptureMemberRole: URL] {
        let manager = FileManager.default
        func present(_ name: String) -> URL? {
            let url = directory.appendingPathComponent(name)
            return manager.fileExists(atPath: url.path) ? url : nil
        }

        var members: [CaptureMemberRole: URL] = [:]
        if let marker = present("marker.jpg") {
            members[.markerImage] = marker
            if let track = present("marker.pose.json") { members[.markerPose] = track }
        }
        if kind != .trackcamera, let plate = present("plate.jpg") {
            members[.plateImage] = plate
        }
        if kind != .stillphoto, let movie = present("movie.mp4") {
            members[.movie] = movie
            if kind == .trackcamera {
                if let track = present("movie.pose.json") { members[.moviePose] = track }
                if let depth = present("movie.depth.bin"), let confidence = present("movie.conf.bin") {
                    members[.depth] = depth
                    members[.confidence] = confidence
                }
            }
        }
        return members
    }

    private func removeFiles(named names: [String]) {
        guard let directory = workingDirectory else { return }
        for name in names {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func removeWorkingDirectory() {
        if let directory = workingDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        workingDirectory = nil
    }
}
