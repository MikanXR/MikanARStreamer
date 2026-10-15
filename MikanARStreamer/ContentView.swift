import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        let session = appState.streamingSession
        VideoView(session: session, flow: session.flowSession, poller: session.alignmentPoller)
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState.shared)
}
