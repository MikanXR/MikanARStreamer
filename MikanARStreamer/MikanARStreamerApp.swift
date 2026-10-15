import SwiftUI
import ARKit
import UIKit

@main
struct MikanARStreamerApp: App {
    @StateObject private var appState = AppState.shared
    @Environment(\.scenePhase) private var scenePhase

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
                    // video view restarts the preview when the scene is active again.
                    appState.streamingSession.stopCapture()
                }
                .onAppear { appState.discoverIfNeeded() }
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active { appState.discoverIfNeeded() }
                }
                .onReceive(appState.streamingSession.$connectionStatus) { _ in
                    updateIdleTimer()
                }
                .onReceive(appState.streamingSession.$recordingState) { _ in
                    updateIdleTimer()
                }
        }
    }

    /// Keep the screen awake only while a session is streaming or recording.
    private func updateIdleTimer() {
        let session = appState.streamingSession
        let streaming: Bool
        switch session.connectionStatus {
        case .connecting, .ready: streaming = true
        case .stopped, .failed: streaming = false
        }
        let recording: Bool
        if case .recording = session.recordingState {
            recording = true
        } else {
            recording = false
        }
        UIApplication.shared.isIdleTimerDisabled = streaming || recording
    }
}
