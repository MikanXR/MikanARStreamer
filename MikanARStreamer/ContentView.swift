import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VideoView(session: appState.streamingSession)
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState.shared)
}
