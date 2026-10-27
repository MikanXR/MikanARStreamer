import Foundation
import SwiftUI

final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    /// The single streaming session for the app's lifetime, shared with the settings UI.
    let streamingSession = StreamingSession()

    /// Bonjour search for the editor, run by ``discoverIfNeeded()``.
    let discovery = MikanDiscovery()

    /// The connection to the editor's client API, kept up whenever a host is known so the
    /// editor can be asked things whether or not video is streaming.
    let editorClient = MikanClient()

    /// Follows the stream's alignment through the client, for stream mode's prompt.
    let alignmentMonitor: AlignmentMonitor

    /// Receives the editor's composited output while streaming, asked for through the client.
    let returnFeed: ReturnFeedReceiver

    private init() {
        alignmentMonitor = AlignmentMonitor(client: editorClient)
        returnFeed = ReturnFeedReceiver(client: editorClient)

        // The client as the editor sees it, beside the session's own debug commands
        let client = editorClient
        let monitor = alignmentMonitor
        let feed = returnFeed
        DebugChannel.shared.registerCommand("client") { argument in
            guard argument.isEmpty || argument == "status" else { return ["usage: client [status]"] }
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated { client.statusLines() + ["alignment \(monitor.state)"] + feed.statusLines() }
            }
        }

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

    /// Points the editor client at the host whenever one is known, like the debug
    /// channel: independent of streaming, and re-pointed when the editor moves.
    @MainActor
    func connectEditorClient(host: String) {
        guard AppSettings.isValidHost(host) else { return }
        let defaults = UserDefaults.standard
        let port = defaults.object(forKey: SettingsKey.websocketPort) as? Int ?? SettingsDefault.websocketPort
        editorClient.connect(host: host, port: port)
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
