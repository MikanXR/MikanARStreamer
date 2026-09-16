import SwiftUI

/// Session controls overlaid on the live video: settings, the capture mode,
/// the marker toggle, status, and the mode's primary action.
///
/// There is deliberately no origin control here. The tracking origin is a
/// MikanXR stage-space concern, solved in the editor by its Align Camera flow,
/// and this app streams and records raw ARKit world poses without knowing that
/// space exists.
///
/// Laid out along the screen's long edge so it never covers the middle of the
/// frame: a vertical bar down the right in landscape, a horizontal bar across the
/// top in portrait. Landscape is detected from a compact vertical size class,
/// which is what an iPhone reports on its side.
struct StatusBarView: View {
    let mode: CaptureMode
    /// Streaming and recording both lock the mode, since switching mid-run
    /// would re-point the frame consumer under a live session.
    let modeLocked: Bool
    let status: SessionConnectionStatus
    let recordingState: RecordingState
    let lastCaptureName: String?
    let isActive: Bool
    let isMarkerArmed: Bool
    let onSettings: () -> Void
    let onCaptures: () -> Void
    let onSelectMode: (CaptureMode) -> Void
    let onToggleMarker: () -> Void
    let onPrimaryAction: () -> Void

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isLandscape: Bool { verticalSizeClass == .compact }

    var body: some View {
        Group {
            if isLandscape {
                VStack(spacing: 18) {
                    controls
                }
                .padding(.vertical, 16)
                .padding(.horizontal, 12)
            } else {
                HStack(spacing: 18) {
                    controls
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
            }
        }
        .background(.ultraThinMaterial, in: Capsule())
    }

    @ViewBuilder
    private var controls: some View {
        Button(action: onSettings) {
            Image(systemName: "gearshape.fill")
        }
        .accessibilityLabel("Settings")

        // Disabled while a recording runs rather than hidden: the frames are
        // still being written, so the file the sheet would list is incomplete.
        Button(action: onCaptures) {
            Image(systemName: "photo.stack")
        }
        .accessibilityLabel("Captures")
        .disabled(recordingState != .idle)

        modePicker

        markerToggle

        statusIndicator

        primaryButton
    }

    // MARK: - Mode

    /// Three icon buttons along the bar's own axis rather than a segmented
    /// picker, which only lays out horizontally and would not fit the
    /// landscape rail.
    private var modePicker: some View {
        Group {
            if isLandscape {
                VStack(spacing: 14) { modeButtons }
            } else {
                HStack(spacing: 14) { modeButtons }
            }
        }
        .disabled(modeLocked)
    }

    @ViewBuilder
    private var modeButtons: some View {
        ForEach(CaptureMode.allCases) { candidate in
            Button {
                onSelectMode(candidate)
            } label: {
                Image(systemName: candidate.systemImage)
                    .foregroundStyle(candidate == mode ? Color.accentColor : Color.secondary)
            }
            .accessibilityLabel(candidate.label)
            .accessibilityAddTraits(candidate == mode ? .isSelected : [])
        }
    }

    // MARK: - Marker

    /// Arms the next capture as the marker reference for the last take. Only
    /// the recording modes produce files, so streaming has nothing to arm.
    @ViewBuilder
    private var markerToggle: some View {
        if mode != .stream {
            Button(action: onToggleMarker) {
                Image(systemName: isMarkerArmed ? "viewfinder.circle.fill" : "viewfinder.circle")
                    .foregroundStyle(isMarkerArmed ? Color.orange : Color.secondary)
            }
            .accessibilityLabel(isMarkerArmed ? "Marker reference armed" : "Arm marker reference")
            .disabled(isActive)
        }
    }

    // MARK: - Status

    private var statusIndicator: some View {
        // The dot alone in landscape: a vertical bar has no room for the text
        // without rotating it, and the icon plus colour already carries the state.
        Group {
            if isLandscape {
                Circle()
                    .fill(statusColor)
                    .frame(width: 12, height: 12)
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    statusText
                        .font(.footnote)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityLabel(statusAccessibilityText)
    }

    // Mirrors SettingsView's presentation of the streaming status, including
    // the failure reason, so the two screens never disagree about it.
    private var statusColor: Color {
        switch mode {
        case .stream:
            switch status {
            case .stopped: return .gray
            case .connecting: return .yellow
            case .ready: return .green
            case .failed: return .red
            }
        case .video:
            switch recordingState {
            case .idle: return .gray
            case .recording: return .red
            case .finishing: return .yellow
            }
        case .photo:
            return lastCaptureName == nil ? .gray : .green
        }
    }

    @ViewBuilder
    private var statusText: some View {
        switch mode {
        case .stream:
            Text(streamStatusText)
        case .video:
            switch recordingState {
            case .idle:
                Text(lastCaptureName.map { "Saved \($0)" } ?? "Ready to record")
            case .recording(let since):
                // A live elapsed count, which Text keeps ticking on its own
                HStack(spacing: 4) {
                    Text("Recording")
                    Text(since, style: .timer)
                        .monospacedDigit()
                }
            case .finishing:
                Text("Saving…")
            }
        case .photo:
            Text(lastCaptureName.map { "Saved \($0)" } ?? "Ready")
        }
    }

    private var streamStatusText: String {
        switch status {
        case .stopped: return "Disconnected"
        case .connecting: return "Connecting…"
        case .ready: return "Connected"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }

    private var statusAccessibilityText: String {
        switch mode {
        case .stream:
            return streamStatusText
        case .video:
            switch recordingState {
            case .idle: return lastCaptureName.map { "Saved \($0)" } ?? "Ready to record"
            case .recording: return "Recording"
            case .finishing: return "Saving"
            }
        case .photo:
            return lastCaptureName.map { "Saved \($0)" } ?? "Ready"
        }
    }

    // MARK: - Primary action

    private var primaryButton: some View {
        Button(action: onPrimaryAction) {
            Image(systemName: primaryImage)
                .foregroundStyle(primaryColor)
        }
        .accessibilityLabel(primaryLabel)
        .disabled(recordingState == .finishing)
    }

    private var primaryImage: String {
        switch mode {
        case .stream: return isActive ? "pause.fill" : "play.fill"
        case .video: return isActive ? "stop.fill" : "record.circle"
        case .photo: return "camera.shutter.button.fill"
        }
    }

    private var primaryColor: Color {
        mode == .video ? .red : .primary
    }

    private var primaryLabel: String {
        switch mode {
        case .stream: return isActive ? "Disconnect" : "Connect"
        case .video: return isActive ? "Stop Recording" : "Record"
        case .photo: return "Take Photo"
        }
    }
}
