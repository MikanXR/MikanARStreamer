import SwiftUI
import ARKit

@main
struct MikanARStreamerApp: App {
    @StateObject private var appState = AppState.shared
    @State private var lidarSupported: Bool = false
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
                lidarSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
                hasChecked = true
            }
        }
    }
}
