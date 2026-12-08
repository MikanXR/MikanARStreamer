import Foundation
import UIKit

/// Screenshots the app's own UI on request from the editor.
///
/// The device offers no screenshot facility a script can drive: `devicectl` can
/// copy files out of an app container but cannot capture a screen, and
/// `simctl io screenshot` is simulator only. Since the debug channel already
/// carries commands to this app, the app can take the picture itself and leave
/// it somewhere `devicectl device copy from` can reach:
///
///     python tools/automate.py "arkit send screenshot"
///     xcrun devicectl device copy from --device <id> \
///       --domain-type appDataContainer --domain-identifier com.mikanxr.mikanarstreamer \
///       --source Documents/<name>.png --destination <local path>
///
/// The image travels as a file rather than as base64 over the channel itself,
/// which keeps a line-oriented text protocol from having to carry megabytes.
enum ScreenCapture {

    /// Register the `screenshot` command. Called once at startup.
    static func registerDebugCommand() {
        DebugChannel.shared.registerCommand("screenshot") { argument in
            let name = sanitize(argument.isEmpty ? "screenshot" : argument)
            return capture(named: name)
        }
    }

    /// Capture the key window and write it into the app's Documents directory,
    /// replying with the container-relative path a copy command needs.
    private static func capture(named name: String) -> [String] {
        // UIKit must be touched on the main actor, and the command handler runs
        // on the channel's own queue and must answer synchronously. The result
        // travels through a box rather than a captured var, which Swift 6 rejects
        // as a data race; the semaphore is what actually orders the two accesses.
        // The timeout keeps a wedged main thread from hanging the channel, which
        // would take the editor's command down with it.
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)

        Task { @MainActor in
            box.value = captureOnMain(named: name)
            done.signal()
        }

        if done.wait(timeout: .now() + 5) == .timedOut {
            return ["error capture timed out"]
        }
        return box.value
    }

    /// Carries the result back from the main actor. Unchecked because the
    /// semaphore, not the type, establishes the ordering: exactly one write
    /// happens before the signal and one read after the wait.
    private final class ResultBox: @unchecked Sendable {
        var value: [String] = ["error capture produced no result"]
    }

    @MainActor
    private static func captureOnMain(named name: String) -> [String] {
        guard let window = keyWindow() else {
            return ["error no key window"]
        }

        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            return ["error window has no size"]
        }

        let renderer = UIGraphicsImageRenderer(bounds: bounds)
        let image = renderer.image { _ in
            // drawHierarchy rather than layer.render(in:), because the camera
            // preview is a Metal-backed ARSCNView and layer rendering leaves
            // GPU-drawn content blank. afterScreenUpdates forces a commit first
            // so the capture includes the current frame rather than the previous.
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }

        guard let data = image.pngData() else {
            return ["error png encode failed"]
        }

        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = directory.appendingPathComponent("\(name).png")

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return ["error write failed \(error.localizedDescription)"]
        }

        return [
            "path Documents/\(name).png",
            "width \(Int(image.size.width * image.scale))",
            "height \(Int(image.size.height * image.scale))",
            "bytes \(data.count)"
        ]
    }

    /// Closures rather than key paths: `windows` and `isKeyWindow` are
    /// main-actor isolated, and Swift 6 refuses to form a key path to those.
    @MainActor
    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
    }

    /// Keep the name a single safe path component, since it is chosen remotely.
    private static func sanitize(_ raw: String) -> String {
        let allowed = raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        let cleaned = String(String.UnicodeScalarView(allowed))
        return cleaned.isEmpty ? "screenshot" : String(cleaned.prefix(64))
    }
}
