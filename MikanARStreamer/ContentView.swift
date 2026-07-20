import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        SettingsView(session: appState.streamingSession)
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState.shared)
}
