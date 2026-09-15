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
}
