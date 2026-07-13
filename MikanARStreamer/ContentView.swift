import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.measure")
                .font(.system(size: 64))
                .foregroundStyle(.blue)

            Text("Mikan AR Streamer")
                .font(.title.bold())

            Text("Streaming setup complete. Ready to capture.")
                .foregroundStyle(.secondary)
        }
    }
}

#Preview {
    ContentView()
}
