import SwiftUI

/// Session controls overlaid on the live video: settings, the capture mode,
/// status, and the mode's primary action.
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
    /// Streaming and a capture flow both lock the mode, since switching mid-run
    /// would re-point the frame consumer under a live session.
    let modeLocked: Bool
    let status: SessionConnectionStatus
    let recordingState: RecordingState
    let flowState: CaptureFlowState
    let lastCaptureName: String?
    let isStreaming: Bool
    /// The return feed receiver is up, so the swap button is offered
    let returnFeedActive: Bool
    let showingReturnFeed: Bool
    let onToggleReturnFeed: () -> Void
    /// Takes fuse a live mesh, so it can be shown or hidden
    var fusionActive = false
    var showingMesh = false
    var onToggleMesh: () -> Void = {}
    let onSettings: () -> Void
    let onCaptures: () -> Void
    let onSelectMode: (CaptureMode) -> Void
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

        // Disabled while a flow runs rather than hidden: its archive does not
        // exist yet, so the sheet would list nothing new
        Button(action: onCaptures) {
            Image(systemName: "photo.stack")
        }
        .accessibilityLabel("Captures")
        .disabled(flowState.isActive)

        modePicker

        if mode == .stream && returnFeedActive {
            // Swaps the screen between the live camera and the editor's composite
            Button(action: onToggleReturnFeed) {
                Image(systemName: showingReturnFeed ? "iphone.gen3" : "rectangle.on.rectangle")
                    .foregroundStyle(showingReturnFeed ? Color.accentColor : Color.primary)
            }
            .accessibilityLabel(showingReturnFeed ? "Show the camera" : "Show the return feed")
        }

        if mode == .trackCamera && fusionActive {
            // Shows or hides the live mesh over the camera. The fusion keeps
            // running either way.
            Button(action: onToggleMesh) {
                Image(systemName: showingMesh ? "cube.fill" : "cube.transparent")
                    .foregroundStyle(showingMesh ? Color.accentColor : Color.primary)
            }
            .accessibilityLabel(showingMesh ? "Hide mesh" : "Show mesh")
        }

        statusIndicator

        primaryButton
    }

    // MARK: - Mode

    /// Icon buttons along the bar's own axis rather than a segmented picker,
    /// which only lays out horizontally and would not fit the landscape rail.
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
        if mode == .stream {
            switch status {
            case .stopped: return .gray
            case .connecting: return .yellow
            case .ready: return .green
            case .failed: return .red
            }
        }
        switch flowState.step {
        case nil: return lastCaptureName == nil ? .gray : .green
        case .recording: return .red
        case .packing: return .yellow
        default: return flowState.isBusy ? .yellow : .orange
        }
    }

    @ViewBuilder
    private var statusText: some View {
        if mode == .stream {
            Text(streamStatusText)
        } else if case .recording(let since) = recordingState {
            // A live elapsed count, which Text keeps ticking on its own
            HStack(spacing: 4) {
                Text("Recording")
                Text(since, style: .timer)
                    .monospacedDigit()
            }
        } else {
            Text(captureStatusText)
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

    private var captureStatusText: String {
        switch flowState.step {
        case nil: return lastCaptureName.map { "Saved \($0)" } ?? "Ready"
        case .markerImage?: return flowState.isBusy ? "Taking marker image…" : "Marker image"
        case .plateImage?: return flowState.isBusy ? "Taking plate…" : "Clean plate"
        case .readyToRecord?: return "Ready to record"
        case .recording?: return "Recording"
        case .packing?: return "Packing…"
        }
    }

    private var statusAccessibilityText: String {
        mode == .stream ? streamStatusText : captureStatusText
    }

    // MARK: - Primary action

    /// Connect or disconnect in stream mode; otherwise Start Capture, then the
    /// flow's step action, with the prompt itself drawn by the flow overlay.
    private var primaryButton: some View {
        Button(action: onPrimaryAction) {
            Image(systemName: primaryImage)
                .foregroundStyle(primaryColor)
        }
        .accessibilityLabel(primaryLabel)
        .disabled(primaryDisabled)
    }

    private var primaryDisabled: Bool {
        mode != .stream && flowState.isBusy
    }

    private var primaryImage: String {
        if mode == .stream {
            return isStreaming ? "pause.fill" : "play.fill"
        }
        switch flowState.step {
        case nil: return "play.circle"
        case .markerImage?, .plateImage?: return "camera.shutter.button.fill"
        case .readyToRecord?: return "record.circle"
        case .recording?: return "stop.fill"
        case .packing?: return "hourglass"
        }
    }

    private var primaryColor: Color {
        switch flowState.step {
        case .readyToRecord?, .recording?: return .red
        default: return .primary
        }
    }

    private var primaryLabel: String {
        if mode == .stream {
            return isStreaming ? "Disconnect" : "Connect"
        }
        return flowState.step?.actionLabel ?? "Start Capture"
    }
}
