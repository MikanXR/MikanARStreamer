import SwiftUI
import UIKit

/// User-facing configuration screen (Ticket A11).
///
/// All fields persist via `@AppStorage`. The Connect/Disconnect button drives the
/// injected ``StreamingSession``, and a colored indicator reflects `connectionStatus`.
///
/// - Note: Per the ticket's chosen edge-case handling, fields are **disabled while a
///   session is active** — changing configuration requires disconnecting first.
struct SettingsView: View {
    @ObservedObject var session: StreamingSession

    // MARK: - Persisted settings

    @AppStorage(SettingsKey.host) private var host: String = SettingsDefault.host
    @AppStorage(SettingsKey.basePort) private var basePort: Int = SettingsDefault.basePort
    @AppStorage(SettingsKey.bitrate) private var bitrate: BitratePreset = SettingsDefault.bitrate
    @AppStorage(SettingsKey.fps) private var fps: TargetFPS = SettingsDefault.fps
    @AppStorage(SettingsKey.depthEnabled) private var depthEnabled: Bool = SettingsDefault.depthEnabled
    @AppStorage(SettingsKey.sendConfidence) private var sendConfidence: Bool = SettingsDefault.sendConfidence
    @AppStorage(SettingsKey.matteEnabled) private var matteEnabled: Bool = SettingsDefault.matteEnabled

    /// Presents the "camera access needed" alert when permission is denied.
    @State private var showPermissionAlert = false

    // MARK: - RVL test vector capture (ticket A9 follow-up, debug tool)

    @State private var testVectorDescription: String = ""
    @State private var testVectorStatus: String?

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
                depthSection
                controlSection
                if isActive {
                    Section("Telemetry") {
                        StatsOverlayView(stats: session.stats)
                            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                            .listRowBackground(Color.clear)
                    }
                }
                if isActive && depthEnabled {
                    debugSection
                }
            }
            .navigationTitle("Mikan AR Streamer")
            .alert("Camera Access Needed", isPresented: $showPermissionAlert) {
                Button("Open Settings") { openAppSettings() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Mikan AR Streamer needs camera access to capture the AR scene. "
                     + "Enable it in Settings, then try connecting again.")
            }
        }
    }

    // MARK: - Sections

    private var connectionSection: some View {
        Section("Mikan Destination") {
            HStack {
                TextField("Host (IP or hostname)", text: $host)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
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
        }
        .disabled(isActive)
    }

    private var depthSection: some View {
        Section("Depth") {
            Toggle("Stream Depth", isOn: $depthEnabled)
            Toggle("Send Confidence Map", isOn: $sendConfidence)
                .disabled(!depthEnabled)
                .foregroundStyle(depthEnabled ? .primary : .secondary)
            Toggle("Person Matte", isOn: $matteEnabled)
                .disabled(!depthEnabled)
                .foregroundStyle(depthEnabled ? .primary : .secondary)
        }
        .disabled(isActive)
    }

    private var controlSection: some View {
        Section {
            statusRow
            Button(action: toggleConnection) {
                Text(isActive ? "Disconnect" : "Connect")
                    .frame(maxWidth: .infinity)
                    .fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .tint(isActive ? .red : .blue)
            .disabled(!isActive && !hostIsValid)
        }
    }

    /// RVL cross-check test-vector capture (ticket A9 follow-up) - a debug tool to
    /// get real on-device depth captures into `docs/rvl_test_vectors.json`, rather
    /// than the synthetic/transliterated vectors used so far. Only shown while
    /// streaming with depth enabled, since that's the only time a real depth
    /// buffer is available to capture.
    private var debugSection: some View {
        Section("Debug: RVL Test Vector Capture") {
            TextField("Description (e.g. hand_closeup)", text: $testVectorDescription)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)

            Button("Capture Next Depth Frame") {
                captureTestVector()
            }
            .disabled(testVectorDescription.trimmingCharacters(in: .whitespaces).isEmpty)

            if let testVectorStatus {
                Text(testVectorStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("Exports to \(RVLTestVectorExporter.exportedFilePath) — pull it via the Files app "
                 + "(On My iPhone/iPad > Mikan AR Streamer) and copy into docs/rvl_test_vectors.json "
                 + "in both repos.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 12, height: 12)
            Text(statusText)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Status presentation

    private var statusColor: Color {
        switch session.connectionStatus {
        case .stopped: return .gray
        case .connecting: return .yellow
        case .ready: return .green
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch session.connectionStatus {
        case .stopped: return "Disconnected"
        case .connecting: return "Connecting…"
        case .ready: return "Streaming"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }

    // MARK: - Actions

    private func toggleConnection() {
        if isActive {
            session.stop()
            return
        }

        // Gate on camera permission — ARKit fails silently without it.
        switch ARCaptureController.cameraAuthorization() {
        case .authorized:
            startSession()
        case .notDetermined:
            ARCaptureController.requestCameraAccess { granted in
                if granted { startSession() } else { showPermissionAlert = true }
            }
        case .denied:
            showPermissionAlert = true
        }
    }

    private func startSession() {
        let settings = AppSettings(
            host: host,
            basePort: basePort,
            bitrate: bitrate,
            fps: fps,
            depthEnabled: depthEnabled,
            sendConfidence: sendConfidence,
            matteEnabled: matteEnabled
        )
        session.start(config: settings.streamingConfig)
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func captureTestVector() {
        let description = testVectorDescription.trimmingCharacters(in: .whitespaces)
        guard !description.isEmpty else { return }

        testVectorStatus = "Waiting for next depth frame…"
        session.captureNextDepthFrameAsTestVector(description: description) { result in
            switch result {
            case .success:
                testVectorStatus = "Captured \"\(description)\" ✓"
            case .failure(let error):
                testVectorStatus = "Capture failed: \(error.localizedDescription)"
            }
        }
    }
}

#Preview {
    SettingsView(session: StreamingSession())
}
