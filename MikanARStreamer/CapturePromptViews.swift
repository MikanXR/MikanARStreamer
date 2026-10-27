import SwiftUI

/// The guided flow's prompt over the live video: the step's instruction, why
/// the flow restarted or stopped early when it did, and the step's action
/// beside Cancel. The status bar's primary button does the same action, so an
/// operator can use whichever hand is free.
struct CaptureFlowPromptView: View {
    let state: CaptureFlowState
    let onAction: () -> Void
    let onCancel: () -> Void
    let onDismissNotice: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let kind = state.kind {
                Text(kind.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let step = state.step {
                Text(step.prompt)
                    .font(.body)
            }

            if let notice = state.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            HStack {
                if state.isActive {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .disabled(state.step == .packing)

                    Spacer()

                    if let label = state.step?.actionLabel {
                        Button(label, action: onAction)
                            .buttonStyle(.borderedProminent)
                            .tint(state.step == .readyToRecord || state.step == .recording ? .red : .accentColor)
                            .disabled(state.isBusy)
                    } else {
                        ProgressView()
                    }
                } else {
                    Spacer()
                    Button("OK", action: onDismissNotice)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }
}

/// Stream mode's alignment prompt: up while the editor says the stream is not
/// aligned to its stage, so the operator shows it the origin marker. The
/// editor solves the alignment itself and the prompt clears on its own.
/// Dismissable only when the editor cannot be asked, since then the prompt
/// has nothing more to say.
struct AlignmentPromptView: View {
    let state: AlignmentState
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Align the stream", systemImage: "scope")
                .font(.headline)

            Text(message)
                .font(.footnote)

            if case .unreachable = state {
                HStack {
                    Spacer()
                    Button("Dismiss", action: onDismiss)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }

    private var message: String {
        switch state {
        case .idle, .aligned:
            return ""
        case .unreachable(let reason):
            return "The editor's client API did not answer (\(reason)). Align the camera in the editor instead."
        case .noSource:
            return "The editor has no ARKit video source on this stream's base port."
        case .waiting:
            return "Waiting for the editor to pick up the stream…"
        case .unaligned(let markerVisible):
            return markerVisible
                ? "Marker in view. Hold still while the editor solves the alignment."
                : "Point the camera at the origin marker so the editor can align the stream."
        }
    }
}
