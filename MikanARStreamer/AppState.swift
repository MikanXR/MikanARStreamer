import Foundation
import SwiftUI

final class AppState: ObservableObject, @unchecked Sendable {
    static let shared = AppState()

    /// The single streaming session for the app's lifetime, shared with the settings UI.
    let streamingSession = StreamingSession()

    private init() {
        // Registered here rather than from a view, so the command exists from
        // launch and does not depend on which screen happens to be on.
        ScreenCapture.registerDebugCommand()
        MarkerOrigin.registerDebugCommands(session: streamingSession)
    }
}
