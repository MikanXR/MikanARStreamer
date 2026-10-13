import Foundation

/// Where captured photos and movies go, and how they are named.
///
/// Everything lands in the app's Documents directory so `devicectl device copy
/// from` and the Files app can reach it, the same place `ScreenCapture` writes.
/// Deliberately free of AVFoundation and UIKit so the naming rules can be unit
/// tested on the simulator.
enum CaptureStore {

    /// The app's Documents directory.
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// A take name for a capture started at `date`: `take_YYYYMMDD_HHMMSS` in
    /// local time, so names sort chronologically and read as the clock the user
    /// was looking at. The formatter is built per call because `DateFormatter`
    /// is not `Sendable` and a take is named once, not per frame.
    static func makeTakeName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "take_\(formatter.string(from: date))"
    }

    /// The name of the marker photo that accompanies a take.
    static func markerName(for takeName: String) -> String {
        "\(takeName)_marker"
    }

    /// Keep a name a single safe path component: alphanumerics, `-` and `_`,
    /// at most 64 characters. Names may arrive from the debug channel, so this
    /// is what stops one from escaping the Documents directory.
    static func sanitize(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        let cleaned = String(String.UnicodeScalarView(allowed))
        return cleaned.isEmpty ? "take" : String(cleaned.prefix(64))
    }

    /// The full path for a media file named `name` with extension `ext`.
    static func mediaURL(name: String, ext: String) -> URL {
        documentsDirectory.appendingPathComponent(name).appendingPathExtension(ext)
    }

    /// The container-relative path a `devicectl device copy from` command needs.
    static func relativePath(_ url: URL) -> String {
        "Documents/\(url.lastPathComponent)"
    }

    // MARK: - Browsing what has been captured

    /// Every photo and movie in `directory`, newest first, each paired with its
    /// pose sidecar and its depth sidecars when they are on disk.
    ///
    /// Only the two media extensions this app writes are listed. A sidecar with
    /// no media beside it is not a capture and is skipped, so a half-deleted
    /// set cannot appear as a row that has nothing to upload.
    static func listCaptures(in directory: URL = documentsDirectory) -> [Capture] {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]

        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var captures: [Capture] = []
        for entry in entries {
            guard let kind = CaptureKind(fileExtension: entry.pathExtension) else { continue }

            let values = try? entry.resourceValues(forKeys: Set(keys))
            let sidecar = PoseTrack.sidecarURL(for: entry)
            let depth = DepthTrack.depthSidecarURL(for: entry)
            let confidence = DepthTrack.confidenceSidecarURL(for: entry)

            captures.append(Capture(
                mediaURL: entry,
                kind: kind,
                sidecarURL: manager.fileExists(atPath: sidecar.path) ? sidecar : nil,
                depthURL: manager.fileExists(atPath: depth.path) ? depth : nil,
                confidenceURL: manager.fileExists(atPath: confidence.path) ? confidence : nil,
                createdAt: values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast,
                byteCount: Int64(values?.fileSize ?? 0)
            ))
        }

        // Name descending breaks a tie, which matters because take names carry
        // the clock: two files written in the same second still order sensibly.
        return captures.sorted {
            $0.createdAt == $1.createdAt ? $0.name > $1.name : $0.createdAt > $1.createdAt
        }
    }

    /// Remove a capture and every sidecar beside it. A missing sidecar is not
    /// an error: the media is what the user asked to delete, and a photo whose
    /// write was interrupted may never have had one.
    static func delete(_ capture: Capture) throws {
        let manager = FileManager.default
        try manager.removeItem(at: capture.mediaURL)

        let sidecars = [
            PoseTrack.sidecarURL(for: capture.mediaURL),
            DepthTrack.depthSidecarURL(for: capture.mediaURL),
            DepthTrack.confidenceSidecarURL(for: capture.mediaURL)
        ]
        for sidecar in sidecars where manager.fileExists(atPath: sidecar.path) {
            try manager.removeItem(at: sidecar)
        }
    }
}

// MARK: - Capture

/// Which of the two media kinds a capture is. Derived from the extension rather
/// than stored, because the file on disk is the only record that survives a
/// relaunch.
enum CaptureKind: String, Sendable {
    case photo
    case movie

    init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "jpg": self = .photo
        case "mp4": self = .movie
        default: return nil
        }
    }
}

/// One capture on disk: the media file, the sidecars beside it, and the file
/// facts a list row shows without touching the file again.
struct Capture: Identifiable, Hashable, Sendable {
    let mediaURL: URL
    let kind: CaptureKind
    /// The `<take>.pose.json` beside the media, or nil when none was written.
    let sidecarURL: URL?
    /// The `<take>.depth.bin` and `<take>.conf.bin` beside a movie that
    /// recorded LiDAR depth, or nil for one that did not.
    let depthURL: URL?
    let confidenceURL: URL?
    let createdAt: Date
    let byteCount: Int64

    var id: URL { mediaURL }

    /// Whether both depth sidecars are present. One without the other is a
    /// broken take, and is neither shown nor uploaded as having depth.
    var hasDepth: Bool { depthURL != nil && confidenceURL != nil }

    /// Every sidecar to send or delete with the media, in upload order.
    var sidecarURLs: [URL] {
        var urls: [URL] = []
        if let sidecarURL { urls.append(sidecarURL) }
        if hasDepth, let depthURL, let confidenceURL {
            urls.append(depthURL)
            urls.append(confidenceURL)
        }
        return urls
    }

    /// File name including the extension, which is what the upload and the
    /// `captures` debug commands address a capture by.
    var name: String { mediaURL.lastPathComponent }

    /// The take name without the extension.
    var takeName: String { mediaURL.deletingPathExtension().lastPathComponent }

    /// Whether this is the marker reference for a take rather than a take.
    var isMarker: Bool { takeName.hasSuffix("_marker") }
}
