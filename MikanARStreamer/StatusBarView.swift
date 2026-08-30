import SwiftUI

/// Session controls overlaid on the live video: settings, connection status,
/// and connect/disconnect.
///
/// There is deliberately no origin control here. The tracking origin is a
/// MikanXR stage-space concern, solved in the editor by its Align Camera flow,
/// and this app streams raw ARKit world poses without knowing that space exists.
///
/// Laid out along the screen's long edge so it never covers the middle of the
/// frame: a vertical bar down the right in landscape, a horizontal bar across the
/// top in portrait. Landscape is detected from a compact vertical size class,
/// which is what an iPhone reports on its side.
struct StatusBarView: View {
    let status: SessionConnectionStatus
    let isActive: Bool
    let onSettings: () -> Void
    let onToggleConnection: () -> Void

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

        statusIndicator

        Button(action: onToggleConnection) {
            Image(systemName: isActive ? "pause.fill" : "play.fill")
        }
        .accessibilityLabel(isActive ? "Disconnect" : "Connect")
    }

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
                    Text(statusText)
                        .font(.footnote)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityLabel(statusText)
    }

    // Mirrors SettingsView's presentation of the same status, including the
    // failure reason, so the two screens never disagree about the session state.
    private var statusColor: Color {
        switch status {
        case .stopped: return .gray
        case .connecting: return .yellow
        case .ready: return .green
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch status {
        case .stopped: return "Disconnected"
        case .connecting: return "Connecting…"
        case .ready: return "Connected"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }
}
