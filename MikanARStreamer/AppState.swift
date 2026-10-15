import Foundation
import SwiftUI

final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    /// The single streaming session for the app's lifetime, shared with the settings UI.
    let streamingSession = StreamingSession()

    /// Bonjour search for the editor, run by ``discoverIfNeeded()``.
    let discovery = MikanDiscovery()

    private init() {
        // Registered here rather than from a view, so the command exists from
        // launch and does not depend on which screen happens to be on.
        ScreenCapture.registerDebugCommand()

        // Takes an earlier build left loose in Documents become archives, and
        // the working directory of a flow a crash cut short goes. Off the main
        // thread because a movie's first frame has to be decoded for its
        // marker image, and before any flow can start, so no live working
        // directory is in the way.
        Task.detached(priority: .utility) {
            let documents = CaptureStore.documentsDirectory
            LegacyCapturePacker.removeStaleWorkingDirectories(in: documents)
            LegacyCapturePacker.packLooseCaptures(in: documents)
        }
    }

    /// Starts a Bonjour search when auto-discovery is on and nothing is using
    /// the current destination. An active session or recording is never
    /// disturbed, since a found editor rewrites the persisted host and ports.
    @MainActor
    func discoverIfNeeded() {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: SettingsKey.autoDiscover) as? Bool ?? SettingsDefault.autoDiscover
        guard enabled else { return }
        switch streamingSession.connectionStatus {
        case .connecting, .ready: return
        case .stopped, .failed: break
        }
        if case .recording = streamingSession.recordingState { return }
        discovery.stop()
        discovery.start()
    }
}
