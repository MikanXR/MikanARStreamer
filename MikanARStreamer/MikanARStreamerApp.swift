import SwiftUI
import ARKit
import UIKit

@main
struct MikanARStreamerApp: App {
    @StateObject private var appState = AppState.shared
    @State private var lidarSupported: Bool = false
    @State private var personSegmentationSupported: Bool = false
    @State private var hasChecked = false

    var body: some Scene {
        WindowGroup {
            Group {
                if hasChecked {
                    if lidarSupported {
                        ContentView()
                            .environmentObject(appState)
                    } else {
                        CapabilityCheckView()
                    }
                } else {
                    ProgressView()
                }
            }
            .task {
                // Note: supportsFrameSemantics may return false on simulators
                // without LiDAR — this is expected and handled gracefully.
                lidarSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
                // Person-segmentation is an optional capability (A17-class devices). Unlike
                // LiDAR it does NOT gate the app — the matte is simply unavailable when
                // unsupported, matching the "ignored when the device doesn't support it"
                // convention — so we only record the signal here.
                personSegmentationSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentation)
                hasChecked = true
            }
            .onReceive(NotificationCenter.default.publisher(
                for: UIApplication.willResignActiveNotification)) { _ in
                // ARKit sessions don't run backgrounded; stop cleanly when we resign
                // active so we don't waste battery or leave the connection half-open.
                // stop() fully tears down (flushes the encoder, cancels sockets) so a
                // later start() re-initializes from scratch.
                appState.streamingSession.stop()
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
