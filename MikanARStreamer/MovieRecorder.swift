import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

/// What a finished recording produced.
struct MovieRecordingResult: Sendable {
    let movieURL: URL
    let poseTrackURL: URL
    let framesWritten: Int
    let framesDropped: Int
    /// Span between the first and last written frame's presentation time.
    let duration: TimeInterval
    /// The depth sidecars, when depth was asked for and the sensor delivered
    /// at least one frame. Nil otherwise, and nothing is on disk.
    let depthTrack: DepthTrackSummary?
}

enum MovieRecorderError: Error, LocalizedError {
    case alreadyRecording
    case notRecording
    case noFramesWritten
    case inputRejected
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "A recording is already in progress"
        case .notRecording: return "No recording is in progress"
        case .noFramesWritten: return "The recording received no frames"
        case .inputRejected: return "The asset writer rejected the video input"
        case .writerFailed(let detail): return "Asset writer failed: \(detail)"
        }
    }
}

/// Records captured frames to an H.264 MP4 and writes the matching pose track.
///
/// All mutable state is confined to a dedicated serial queue so the recorder is
/// safe to feed from ARKit's capture thread. ``append(_:)`` enqueues and returns
/// immediately; the frame's pixel buffer never leaves the queue, which is what
/// lets `CapturedFrame`'s single-consumer contract hold.
final class MovieRecorder: @unchecked Sendable {

    // MARK: - Public API

    init() {
        queue = DispatchQueue(
            label: "com.mikanxr.mikanarstreamer.MovieRecorder",
            target: .global(qos: .userInitiated)
        )
    }

    /// Whether a recording has been started and not yet finished. Readable from
    /// any thread, so the UI can poll it without hopping onto the queue.
    var isRecording: Bool {
        recordingFlag.withLock { $0 }
    }

    /// Create the writer and open the file. Runs synchronously on the queue so
    /// a writer that cannot be created is reported to the caller as a throw
    /// rather than as a later dropped-frame count. With `recordDepth` the
    /// frames' depth goes to the two binary sidecars beside the movie.
    func start(url: URL, width: Int, height: Int, fps: Int, bitrate: Int, sessionId: String,
               recordDepth: Bool = false) throws {
        try queue.sync {
            try doStart(url: url, width: width, height: height, fps: fps, bitrate: bitrate, sessionId: sessionId,
                        recordDepth: recordDepth)
        }
    }

    /// Depth records that carried a real frame so far. Readable from any
    /// thread, for the stats line.
    var depthFramesWritten: Int {
        depthFramesWrittenCount.withLock { $0 }
    }

    /// Append a captured frame. Call from ARKit's capture thread; returns immediately.
    func append(_ frame: CapturedFrame) {
        queue.async { [weak self] in
            self?.doAppend(frame)
        }
    }

    /// Close the file, write the pose track next to it, and report the result.
    /// The completion is called on the recorder's queue.
    func finish(completion: @escaping @Sendable (Result<MovieRecordingResult, Error>) -> Void) {
        queue.async { [weak self] in
            self?.doFinish(completion: completion)
        }
    }

    // MARK: - Internal state

    private let queue: DispatchQueue
    private let recordingFlag = OSAllocatedUnfairLock(initialState: false)
    private let depthFramesWrittenCount = OSAllocatedUnfairLock(initialState: 0)

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var poseTrack: PoseTrackWriter?
    private var depthTrack: DepthTrackWriter?
    private var depthSizeMismatchLogged = false
    private var outputURL: URL?
    private var sessionStarted = false
    private var firstPresentationTime = CMTime.invalid
    private var lastPresentationTime = CMTime.invalid
    private var framesWritten = 0
    private var framesDropped = 0

    // MARK: - Queue-confined implementation

    private func doStart(url: URL, width: Int, height: Int, fps: Int, bitrate: Int, sessionId: String,
                         recordDepth: Bool) throws {
        guard writer == nil else { throw MovieRecorderError.alreadyRecording }

        // AVAssetWriter refuses to overwrite, so a retried take name must not
        // fail on the leftover of the previous attempt.
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // Microsecond timescales on both the movie and the track, because the
        // presentation times are the capture timestamps in microseconds and a
        // coarser container timescale would round them.
        writer.movieTimeScale = 1_000_000

        // Mirrors the VideoToolbox session in H264Encoder so a recording looks
        // like the live stream: Main profile, no B-frames, one keyframe per second.
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        input.mediaTimeScale = 1_000_000
        // No transform is set. The sensor delivers landscape frames and the pose
        // track's intrinsics describe that landscape image; a display rotation
        // baked into the file would leave the two disagreeing about which way
        // is up.

        guard writer.canAdd(input) else { throw MovieRecorderError.inputRejected }
        writer.add(input)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: nil
        )

        guard writer.startWriting() else {
            throw MovieRecorderError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }

        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.poseTrack = PoseTrackWriter(sessionId: sessionId, imageWidth: width, imageHeight: height)
        // The sidecar files are created by the first depth frame, not here, so
        // a take whose sensor never delivers leaves nothing beside the movie.
        self.depthTrack = recordDepth
            ? DepthTrackWriter(
                depthURL: DepthTrack.depthSidecarURL(for: url),
                confidenceURL: DepthTrack.confidenceSidecarURL(for: url))
            : nil
        self.depthSizeMismatchLogged = false
        self.outputURL = url
        sessionStarted = false
        firstPresentationTime = .invalid
        lastPresentationTime = .invalid
        framesWritten = 0
        framesDropped = 0
        recordingFlag.withLock { $0 = true }

        DebugLog.info(
            "MovieRecorder",
            "Recording \(width)x\(height) @ \(bitrate)bps to \(url.lastPathComponent)"
                + (recordDepth ? " with depth" : ""))
    }

    private func doAppend(_ frame: CapturedFrame) {
        // Frames that arrive after finish() or before start() belong to no
        // recording, so they are neither written nor counted.
        guard let writer, let input, let adaptor, let poseTrack else { return }

        let presentationTime = CMTime(value: Int64(frame.captureTimestampUs), timescale: 1_000_000)

        if !sessionStarted {
            writer.startSession(atSourceTime: presentationTime)
            sessionStarted = true
            firstPresentationTime = presentationTime
        }

        // A frame the input is not ready for is dropped rather than queued: the
        // writer is in real-time mode and the capture thread must not back up.
        // A dropped frame gets no pose record either, so the track only ever
        // describes frames that are in the file and its index stays the frame
        // index a decoder will hand back.
        guard writer.status == .writing, input.isReadyForMoreMediaData,
              adaptor.append(frame.colorPixelBuffer, withPresentationTime: presentationTime) else {
            framesDropped += 1
            return
        }

        poseTrack.append(frame)
        framesWritten += 1
        lastPresentationTime = presentationTime

        // Appended on the same path as the pose record, after the movie frame
        // is known to be in the file, so the three stay in lockstep.
        appendDepth(frame.depth)
    }

    private func appendDepth(_ depth: DepthFrame?) {
        guard let depthTrack else { return }
        do {
            try depthTrack.append(depth)
            if depth != nil {
                depthFramesWrittenCount.withLock { $0 += 1 }
            }
        } catch DepthTrackWriterError.sizeMismatch(let expected, let actual) {
            // The record was written as zeros; the index is still right.
            if !depthSizeMismatchLogged {
                depthSizeMismatchLogged = true
                DebugLog.warning(
                    "MovieRecorder",
                    "Depth frame \(actual.0)x\(actual.1) does not match the track's \(expected.0)x\(expected.1); "
                        + "recording it as missing")
            }
        } catch {
            // A write failure here means the disk is gone or full; the movie
            // writer will fail the same way and report it at finish.
            DebugLog.error("MovieRecorder", "Depth track write failed: \(error.localizedDescription)")
            depthTrack.cancel()
            self.depthTrack = nil
        }
    }

    private func doFinish(completion: @escaping @Sendable (Result<MovieRecordingResult, Error>) -> Void) {
        guard let writer, let input else {
            completion(.failure(MovieRecorderError.notRecording))
            return
        }

        guard sessionStarted, framesWritten > 0 else {
            // finishWriting on a session that never started is an error in its
            // own right, and an empty movie is of no use, so discard the file.
            writer.cancelWriting()
            depthTrack?.cancel()
            let url = outputURL
            resetState()
            if let url { try? FileManager.default.removeItem(at: url) }
            completion(.failure(MovieRecorderError.noFramesWritten))
            return
        }

        input.markAsFinished()
        // finishWriting's handler runs on an arbitrary thread. Only `self` is
        // captured and the work hops back onto the queue, so every writer field
        // is still read from the one place that mutates it.
        writer.finishWriting { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.completeFinish(completion: completion)
            }
        }
    }

    private func completeFinish(completion: @escaping @Sendable (Result<MovieRecordingResult, Error>) -> Void) {
        guard let writer, let poseTrack, let outputURL else {
            completion(.failure(MovieRecorderError.notRecording))
            return
        }

        let status = writer.status
        let writerError = writer.error
        let written = framesWritten
        let dropped = framesDropped
        let duration = CMTimeGetSeconds(CMTimeSubtract(lastPresentationTime, firstPresentationTime))
        let depthTrack = self.depthTrack
        resetState()

        guard status == .completed else {
            depthTrack?.cancel()
            completion(.failure(writerError ?? MovieRecorderError.writerFailed("status \(status.rawValue)")))
            return
        }

        // The depth files close first, so the pose track's header describes
        // records that are already on disk.
        var depthSummary: DepthTrackSummary?
        do {
            depthSummary = try depthTrack?.finish()
        } catch {
            depthTrack?.cancel()
            completion(.failure(error))
            return
        }
        if let depthSummary {
            poseTrack.setDepthRecordSize(width: depthSummary.width, height: depthSummary.height)
        }

        let poseTrackURL = PoseTrack.sidecarURL(for: outputURL)
        do {
            try poseTrack.write(to: poseTrackURL)
        } catch {
            completion(.failure(error))
            return
        }

        DebugLog.info(
            "MovieRecorder",
            "Finished \(outputURL.lastPathComponent): \(written) frames written, \(dropped) dropped, "
                + "\(String(format: "%.2f", duration))s"
                + (depthSummary.map { ", \($0.framesWritten) depth frames (\($0.framesMissing) missing)" } ?? ""))

        completion(.success(MovieRecordingResult(
            movieURL: outputURL,
            poseTrackURL: poseTrackURL,
            framesWritten: written,
            framesDropped: dropped,
            duration: duration,
            depthTrack: depthSummary
        )))
    }

    /// Clear every per-recording field so the next start() begins clean.
    private func resetState() {
        writer = nil
        input = nil
        adaptor = nil
        poseTrack = nil
        depthTrack = nil
        depthSizeMismatchLogged = false
        depthFramesWrittenCount.withLock { $0 = 0 }
        outputURL = nil
        sessionStarted = false
        firstPresentationTime = .invalid
        lastPresentationTime = .invalid
        framesWritten = 0
        framesDropped = 0
        recordingFlag.withLock { $0 = false }
    }
}
