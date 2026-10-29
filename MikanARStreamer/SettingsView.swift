import SwiftUI
import UIKit

/// Configuration sheet presented over the live video.
///
/// All fields persist via `@AppStorage`. Connecting, disconnecting and the
/// connection indicator live in ``StatusBarView`` over the video rather than
/// here, so this screen is only settings and there is one place that owns the
/// session's lifecycle.
///
/// - Note: Fields that define the stream are **disabled while a session is
///   active** — changing them requires disconnecting first.
struct SettingsView: View {
    @ObservedObject var session: StreamingSession
    @EnvironmentObject private var appState: AppState

    /// Invoked when the user dismisses with Done, which is also what marks the
    /// app as configured so the sheet is not offered again on launch.
    let onDone: () -> Void

    // MARK: - Persisted settings

    @AppStorage(SettingsKey.host) private var host: String = SettingsDefault.host
    @AppStorage(SettingsKey.basePort) private var basePort: Int = SettingsDefault.basePort
    @AppStorage(SettingsKey.uploadPort) private var uploadPort: Int = SettingsDefault.uploadPort
    @AppStorage(SettingsKey.websocketPort) private var websocketPort: Int = SettingsDefault.websocketPort
    @AppStorage(SettingsKey.returnFeed) private var returnFeed: Bool = SettingsDefault.returnFeed
    @AppStorage(SettingsKey.returnFeedPort) private var returnFeedPort: Int = SettingsDefault.returnFeedPort
    @AppStorage(SettingsKey.autoDiscover) private var autoDiscover: Bool = SettingsDefault.autoDiscover
    @AppStorage(SettingsKey.bitrate) private var bitrate: BitratePreset = SettingsDefault.bitrate
    @AppStorage(SettingsKey.fps) private var fps: TargetFPS = SettingsDefault.fps
    @AppStorage(SettingsKey.showFeaturePoints) private var showFeaturePoints: Bool =
        SettingsDefault.showFeaturePoints
    @AppStorage(SettingsKey.showStatistics) private var showStatistics: Bool = SettingsDefault.showStatistics
    @AppStorage(SettingsKey.fusion) private var fusion: Bool = SettingsDefault.fusion
    @AppStorage(SettingsKey.fusionMesh) private var fusionMesh: Bool = SettingsDefault.fusionMesh
    @AppStorage(SettingsKey.fusionPreset) private var fusionPreset: FusionPreset = SettingsDefault.fusionPreset

    // MARK: - Derived state

    /// Whether a session is currently active (connecting or streaming). Editing is
    /// disabled while active.
    private var isActive: Bool {
        switch session.connectionStatus {
        case .connecting, .ready: return true
        case .stopped, .failed: return false
        }
    }

    private var hostIsValid: Bool { AppSettings.isValidHost(host) }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                streamSection
                overlaySection
                if session.supportsSceneDepth {
                    fusionSection
                }
                if isActive {
                    Section {
                        Text("Disconnect to change the stream settings.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDone)
                        .fontWeight(.semibold)
                        .disabled(!hostIsValid)
                }
            }
        }
    }

    // MARK: - Sections

    private var connectionSection: some View {
        Section("Mikan Destination") {
            Toggle("Find MikanXR automatically", isOn: $autoDiscover)
                .onChange(of: autoDiscover) { enabled in
                    if enabled { appState.discoverIfNeeded() } else { appState.discovery.stop() }
                }
            if autoDiscover {
                DiscoveryStatusLine(discovery: appState.discovery)
            }

            HStack {
                TextField("Host (IP or hostname)", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .disabled(autoDiscover)
                if !hostIsValid {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Invalid host")
                }
            }

            Stepper(value: $basePort, in: 1024...65533) {
                HStack {
                    Text("Base Port")
                    Spacer()
                    Text("\(basePort)").foregroundStyle(.secondary)
                }
            }
            .disabled(autoDiscover)

            Stepper(value: $uploadPort, in: 1...65535) {
                HStack {
                    Text("MikanXR HTTP Port")
                    Spacer()
                    Text("\(uploadPort)").foregroundStyle(.secondary)
                }
            }
            .disabled(autoDiscover)

            Stepper(value: $websocketPort, in: 1...65535) {
                HStack {
                    Text("MikanXR API Port")
                    Spacer()
                    Text("\(websocketPort)").foregroundStyle(.secondary)
                }
            }
            .disabled(autoDiscover)
            .onChange(of: websocketPort) { _ in appState.connectEditorClient(host: host) }

            EditorClientStatusLine(client: appState.editorClient)
        }
        .disabled(isActive)
    }

    private var streamSection: some View {
        Section("Video") {
            Picker("Bitrate", selection: $bitrate) {
                ForEach(BitratePreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .pickerStyle(.segmented)

            Picker("Target FPS", selection: $fps) {
                ForEach(TargetFPS.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)

            // The editor sends its composited output back while streaming, and a
            // button on the video screen swaps between it and the live camera
            Toggle("Return feed from MikanXR", isOn: $returnFeed)

            Stepper(value: $returnFeedPort, in: 1024...65535) {
                HStack {
                    Text("Return Feed Port")
                    Spacer()
                    Text("\(returnFeedPort)").foregroundStyle(.secondary)
                }
            }
            .disabled(!returnFeed)
        }
        .disabled(isActive)
    }

    /// ARKit's own debug overlays, plus the session telemetry card. Safe to change
    /// mid-session, unlike the stream settings above, since they only affect what
    /// is drawn over the preview.
    private var overlaySection: some View {
        Section("Overlays") {
            Toggle("Feature Points", isOn: $showFeaturePoints)
            Toggle("Statistics", isOn: $showStatistics)
        }
    }

    /// The live mesh of a Track Camera take. A change starts the take's mesh over.
    private var fusionSection: some View {
        Section {
            Toggle("Live Mesh", isOn: $fusion)
            Group {
                Toggle("Show Mesh", isOn: $fusionMesh)
                Picker("Detail", selection: $fusionPreset) {
                    ForEach(FusionPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
            }
            .disabled(!fusion)
        } header: {
            Text("Live Mesh")
        } footer: {
            Text("While a Track Camera take records, the LiDAR depth is fused into a mesh drawn over the camera, "
                 + "the way MikanXR's occlusion mesh build fuses the take. Tabletop fuses at 8 mm for small "
                 + "subjects, Room at 1.5 cm.")
        }
    }

}

/// One line of discovery progress under the auto-discover toggle.
/// The editor client's state, under the destination settings.
private struct EditorClientStatusLine: View {
    @ObservedObject var client: MikanClient

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var text: String {
        switch client.state {
        case .disconnected: return "Editor API: not connected"
        case .connecting: return "Editor API: connecting…"
        case .connected(let serverVersion, _): return "Editor API: connected, server version \(serverVersion)"
        case .failed(let reason): return "Editor API: \(reason)"
        }
    }
}

private struct DiscoveryStatusLine: View {
    @ObservedObject var discovery: MikanDiscovery

    var body: some View {
        switch discovery.status {
        case .idle:
            EmptyView()
        case .searching:
            Text("Searching for MikanXR...")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .found(let name, let host, _, _):
            Text("Found \(name) at \(host)")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.footnote)
                .foregroundStyle(.orange)
        }
    }
}

#Preview {
    SettingsView(session: StreamingSession(), onDone: {})
        .environmentObject(AppState.shared)
}
