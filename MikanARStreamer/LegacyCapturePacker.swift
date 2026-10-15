import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Packs the loose takes an earlier build left in Documents into capture
/// archives, once, at launch, so takes recorded before the update can still
/// be uploaded.
///
/// The grouping is the editor's: by stem, with `<stem>_marker` as the marker
/// take. A photo with a track or a marker take becomes a stillphoto, a movie
/// with a track a trackcamera with its depth sidecars, a movie without a track
/// but with a marker take a stillcamera, and a movie or photo with neither is
/// left alone. A marker take that is a movie contributes its first frame as
/// the marker image and that frame's pose as a one-frame track. The loose
/// files of a packed take are removed once the archive has been read back.
///
/// Also removes the `<take>.capture/` working directories a crash left behind,
/// since a flow that never finished has no archive to show for them.
enum LegacyCapturePacker {

    static let workingDirectoryExtension = "capture"

    /// Pack every loose take in `directory` and return the archives written.
    @discardableResult
    static func packLooseCaptures(in directory: URL) -> [URL] {
        let takes = collectTakes(in: directory)
        var archives: [URL] = []
        var consumed = Set<String>()

        // Main takes first, then any marker take its main did not take
        let ordered = takes.values.filter { !$0.isMarker } + takes.values.filter { $0.isMarker }
        for take in ordered where take.media != nil && !consumed.contains(take.stem) {
            let marker = takes[CaptureStore.markerName(for: take.stem)].flatMap { $0.media != nil ? $0 : nil }
            guard let plan = plan(take, marker: marker) else { continue }

            do {
                let archive = try pack(plan, in: directory)
                archives.append(archive)
                consumed.insert(take.stem)
                if let marker = plan.marker { consumed.insert(marker.stem) }
                removeFiles(of: take)
                if let marker = plan.marker { removeFiles(of: marker) }
                DebugLog.info("LegacyCapturePacker", "Packed \(take.stem) into \(archive.lastPathComponent)")
            } catch {
                DebugLog.warning("LegacyCapturePacker", "Could not pack \(take.stem): \(error.localizedDescription)")
            }
        }
        return archives
    }

    /// Remove the working directories of flows that never finished.
    static func removeStaleWorkingDirectories(in directory: URL) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        for entry in entries where entry.pathExtension == workingDirectoryExtension {
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                try? manager.removeItem(at: entry)
            }
        }
    }

    /// The editor's rule for a track whose writer never recorded its space: the
    /// editor's recorder makes a 32-character hex id without dashes and records
    /// stage-space poses, the phone's ARKit UUID carries dashes.
    static func poseSpace(forSessionId sessionId: String) -> CapturePoseSpace {
        let isRecorderId = sessionId.count == 32 && sessionId.allSatisfy(\.isHexDigit)
        return isRecorderId ? .stage : .arkitWorld
    }

    // MARK: - Grouping

    /// The loose files that share one stem.
    struct LooseTake {
        let stem: String
        var media: URL?
        var poseTrack: URL?
        var depth: URL?
        var confidence: URL?

        var isMarker: Bool { stem.hasSuffix("_marker") }
        var isPhoto: Bool { media.map { $0.pathExtension.lowercased() == "jpg" } ?? false }
        var files: [URL] { [media, poseTrack, depth, confidence].compactMap { $0 } }
    }

    static func collectTakes(in directory: URL) -> [String: LooseTake] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return [:]
        }

        var takes: [String: LooseTake] = [:]
        func take(_ stem: String) -> LooseTake { takes[stem] ?? LooseTake(stem: stem) }

        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasSuffix(".pose.json") {
                let stem = String(name.dropLast(".pose.json".count))
                guard !stem.hasSuffix(".refined") else { continue }
                var t = take(stem); t.poseTrack = entry; takes[stem] = t
            } else if name.hasSuffix(DepthTrack.depthSuffix) {
                let stem = String(name.dropLast(DepthTrack.depthSuffix.count))
                var t = take(stem); t.depth = entry; takes[stem] = t
            } else if name.hasSuffix(DepthTrack.confidenceSuffix) {
                let stem = String(name.dropLast(DepthTrack.confidenceSuffix.count))
                var t = take(stem); t.confidence = entry; takes[stem] = t
            } else if ["jpg", "mp4"].contains(entry.pathExtension.lowercased()) {
                let stem = entry.deletingPathExtension().lastPathComponent
                var t = take(stem)
                if t.media == nil { t.media = entry }
                takes[stem] = t
            }
        }
        return takes
    }

    /// What a take becomes.
    struct PackPlan {
        let kind: CaptureArchiveKind
        let take: LooseTake
        let marker: LooseTake?
        let mainTrack: PoseTrack?
        let markerTrack: PoseTrack?
        let withDepth: Bool
    }

    static func plan(_ take: LooseTake, marker: LooseTake?) -> PackPlan? {
        let mainTrack = take.poseTrack.flatMap(loadTrack)
        if take.poseTrack != nil, mainTrack == nil {
            DebugLog.warning("LegacyCapturePacker", "Leaving \(take.stem) loose: its pose track could not be read")
            return nil
        }
        var marker = marker
        var markerTrack = marker?.poseTrack.flatMap(loadTrack)
        // The marker only aligns the take when both were recorded in one session
        if let mainSession = mainTrack?.sessionId, let markerSession = markerTrack?.sessionId,
           mainSession != markerSession {
            marker = nil
            markerTrack = nil
        }

        let kind: CaptureArchiveKind
        if take.isPhoto {
            guard mainTrack != nil || marker != nil else { return nil }
            kind = .stillphoto
        } else if mainTrack != nil {
            kind = .trackcamera
        } else if marker != nil {
            kind = .stillcamera
        } else {
            return nil
        }

        let withDepth = kind == .trackcamera && (mainTrack?.hasDepthTrack ?? false)
            && take.depth != nil && take.confidence != nil
        return PackPlan(kind: kind, take: take, marker: marker, mainTrack: mainTrack, markerTrack: markerTrack, withDepth: withDepth)
    }

    // MARK: - Packing

    private static func pack(_ plan: PackPlan, in directory: URL) throws -> URL {
        guard let media = plan.take.media else { throw CaptureArchiveError.badManifest("take has no media") }

        let sessionId = plan.mainTrack?.sessionId ?? plan.markerTrack?.sessionId ?? plan.take.stem
        var manifest = CaptureManifest(
            kind: plan.kind,
            sessionId: sessionId,
            poseSpace: poseSpace(forSessionId: sessionId),
            createdUtc: CaptureManifest.makeCreatedUtc(creationDate(of: media)))

        var members: [CaptureMemberRole: URL] = [:]
        members[plan.kind == .stillphoto ? .plateImage : .movie] = media
        if plan.kind == .trackcamera, let track = plan.take.poseTrack {
            members[.moviePose] = track
            if plan.withDepth, let depth = plan.take.depth, let confidence = plan.take.confidence {
                members[.depth] = depth
                members[.confidence] = confidence
            }
        }

        // A marker movie is reduced to its first frame and that frame's pose
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyCapturePacker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        if let marker = plan.marker, let markerMedia = marker.media {
            if marker.isPhoto {
                members[.markerImage] = markerMedia
                if let track = marker.poseTrack, plan.markerTrack != nil { members[.markerPose] = track }
            } else if let frameURL = try? firstFrameJPEG(of: markerMedia, into: scratch) {
                members[.markerImage] = frameURL
                if let track = plan.markerTrack, let first = track.frames.first {
                    let oneFrame = PoseTrack(
                        format: track.format, version: track.version, sessionId: track.sessionId,
                        imageWidth: track.imageWidth, imageHeight: track.imageHeight,
                        firstCaptureTimestampUs: first.captureTimestampUs,
                        depthWidth: nil, depthHeight: nil, depthUnitMm: nil,
                        frames: [PoseTrackFrame(timeUs: 0, captureTimestampUs: first.captureTimestampUs,
                                                transform: first.transform, fx: first.fx, fy: first.fy,
                                                cx: first.cx, cy: first.cy)])
                    let trackURL = scratch.appendingPathComponent("marker.pose.json")
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    try encoder.encode(oneFrame).write(to: trackURL)
                    members[.markerPose] = trackURL
                }
            }
        }
        manifest.interrupted = false

        let archive = directory.appendingPathComponent(plan.take.stem).appendingPathExtension(plan.kind.fileExtension)
        try CaptureArchiveWriter.write(to: archive, manifest: manifest, memberFiles: members)
        // Read back before the originals go, so a bad archive costs nothing
        _ = try CaptureArchiveReader(url: archive).readManifest()
        return archive
    }

    private static func loadTrack(_ url: URL) -> PoseTrack? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PoseTrack.self, from: data)
    }

    private static func creationDate(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
    }

    private static func removeFiles(of take: LooseTake) {
        for file in take.files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The first frame of a movie as a JPEG in `directory`.
    private static func firstFrameJPEG(of movieURL: URL, into directory: URL) throws -> URL {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movieURL))
        generator.appliesPreferredTrackTransform = false
        var actualTime = CMTime.zero
        let image = try generator.copyCGImage(at: .zero, actualTime: &actualTime)

        let url = directory.appendingPathComponent("marker.jpg")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CaptureArchiveError.cannotWrite("cannot create \(url.lastPathComponent)")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CaptureArchiveError.cannotWrite("cannot encode \(url.lastPathComponent)")
        }
        return url
    }
}
