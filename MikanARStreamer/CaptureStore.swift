import Foundation

/// Where captures go, and how they are named.
///
/// Everything lands in the app's Documents directory so `devicectl device copy
/// from` and the Files app can reach it, the same place `ScreenCapture` writes.
/// Deliberately free of AVFoundation and UIKit so the naming and listing rules
/// can be unit tested on the simulator.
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

    /// The name of the marker take that paired with a loose take, before
    /// captures carried their marker image inside. Kept for the one-time
    /// packing of those takes.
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

    /// The full path for a file named `name` with extension `ext`.
    static func mediaURL(name: String, ext: String) -> URL {
        documentsDirectory.appendingPathComponent(name).appendingPathExtension(ext)
    }

    /// The container-relative path a `devicectl device copy from` command needs.
    static func relativePath(_ url: URL) -> String {
        "Documents/\(url.lastPathComponent)"
    }

    // MARK: - Browsing what has been captured

    /// Every capture archive in `directory`, newest first, with what its
    /// manifest says. An archive whose manifest does not read is skipped
    /// rather than shown as a row that cannot be uploaded.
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
            guard let kind = CaptureArchiveKind(fileExtension: entry.pathExtension) else { continue }
            guard let reader = try? CaptureArchiveReader(url: entry),
                  let manifest = try? reader.readManifest(), manifest.kind == kind else {
                DebugLog.warning("CaptureStore", "Skipping \(entry.lastPathComponent): not a readable capture")
                continue
            }

            let values = try? entry.resourceValues(forKeys: Set(keys))
            captures.append(Capture(
                url: entry,
                manifest: manifest,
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

    /// Remove a capture, which is one file.
    static func delete(_ capture: Capture) throws {
        try FileManager.default.removeItem(at: capture.url)
    }
}

// MARK: - Capture

/// One capture archive on disk: the file, its manifest, and the file facts a
/// list row shows without touching the file again.
struct Capture: Identifiable, Hashable, Sendable {
    let url: URL
    let manifest: CaptureManifest
    let createdAt: Date
    let byteCount: Int64

    var id: URL { url }

    var kind: CaptureArchiveKind { manifest.kind }

    /// Whether the archive carries the LiDAR depth and confidence tracks.
    var hasDepth: Bool { manifest.members[.depth] != nil && manifest.members[.confidence] != nil }

    /// A still camera the phone stopped because the camera moved.
    var isInterrupted: Bool { manifest.interrupted }

    /// File name including the extension, which is what the upload and the
    /// `captures` debug commands address a capture by.
    var name: String { url.lastPathComponent }

    /// The take name without the extension.
    var takeName: String { url.deletingPathExtension().lastPathComponent }

    static func == (lhs: Capture, rhs: Capture) -> Bool { lhs.url == rhs.url }
    func hash(into hasher: inout Hasher) { hasher.combine(url) }
}
