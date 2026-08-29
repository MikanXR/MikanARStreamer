import SwiftUI
import ARKit
import UIKit

@main
struct MikanARStreamerApp: App {
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        WindowGroup {
            // No capability gate. Streaming needs world tracking and a camera,
            // neither of which requires LiDAR: depth was dropped from the wire
            // protocol, so gating on scene depth only excluded devices that can
            // do everything this app now asks of them. ARKit support itself is
            // effectively universal on the deployment target.
            ContentView()
                .environmentObject(appState)
                .onReceive(NotificationCenter.default.publisher(
                    for: UIApplication.willResignActiveNotification)) { _ in
                    // ARKit sessions don't run backgrounded. Stopping capture also
                    // stops streaming (see stopCapture), so this covers both; the
                    // video view restarts the preview when it reappears.
                    appState.streamingSession.stopCapture()
                }
                .onReceive(appState.streamingSession.$connectionStatus) { status in
                    // Keep the screen awake only while a session is active.
                    let active: Bool
                    switch status {
                    case .connecting, .ready: active = true
                    case .stopped, .failed: active = false
                    }
                    UIApplication.shared.isIdleTimerDisabled = active
                }
        }
    }
}
