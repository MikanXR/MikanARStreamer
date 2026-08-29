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

    /// Presents the "camera access needed" alert when permission is denied.
    @State private var showPermissionAlert = false

    /// Guards the autostart so it runs at most once per launch, since a view's
    /// task can be re-run when the view is recreated.
    @State private var hasAutostarted = false

    /// Whether this launch asked to start streaming without a tap, set by
    /// `-autostart 1` on the command line. UserDefaults exposes launch arguments
    /// through its argument domain, which is also why the persisted settings can
    /// be overridden the same way, so an automation host can drive a whole run:
    ///
    ///     -settings.host 192.168.1.80 -settings.basePort 27015 -autostart 1
    ///
    /// The override lasts only for that launch and does not rewrite what is
    /// stored, so it cannot silently change the settings shown next time.
    private var autostartRequested: Bool {
        UserDefaults.standard.bool(forKey: "autostart")
    }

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
                controlSection
                if isActive {
                    Section("Telemetry") {
                        StatsOverlayView(stats: session.stats)
                            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                            .listRowBackground(Color.clear)
                    }
                }
            }
            .navigationTitle("Mikan AR Streamer")
            .task {
                // Goes through toggleConnection so autostart takes the same
                // camera-permission path a tap does, rather than starting a
                // session ARKit would silently refuse to run.
                guard autostartRequested, !hasAutostarted, !isActive else { return }
                hasAutostarted = true
                toggleConnection()
            }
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
            fps: fps
        )
        session.start(config: settings.streamingConfig)
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

#Preview {
    SettingsView(session: StreamingSession())
}
