import SwiftUI

/// Compact on-screen telemetry for debugging a live session (Ticket A13).
///
/// Renders the rolling metrics sampled at ~2 Hz by ``StreamingSession`` — measured
/// FPS, video bitrate, and UDP send errors — plus per-frame counters. Designed to
/// sit as an overlay/card over any live view.
struct StatsOverlayView: View {
    let stats: SessionStats
    var returnFeed: ReturnFeedState = .off

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("FPS", format(stats.measuredFPS, "%.1f"))
            row("Video", "\(format(stats.videoBitrateBps / 1_000_000, "%.2f")) Mbps")
            row("Frames", "\(stats.framesCaptured) cap / \(stats.framesEncoded) enc")
            row("Dropped", "\(stats.framesDropped)", warn: stats.framesDropped > 0)
            row("Send errors", "\(stats.sendErrors)", warn: stats.sendErrors > 0)
            if returnFeed != .off {
                row("Return", returnFeedText, warn: returnFeedWarns)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .padding(10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.white)
    }

    // MARK: - Helpers

    private var returnFeedText: String {
        switch returnFeed {
        case .off: return ""
        case .listening: return "waiting"
        case .receiving(let fps): return "\(format(fps, "%.1f")) fps"
        case .noSignal: return "no signal"
        case .failed(let reason): return reason
        }
    }

    private var returnFeedWarns: Bool {
        switch returnFeed {
        case .noSignal, .failed: return true
        default: return false
        }
    }

    private func row(_ label: String, _ value: String, warn: Bool = false) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(.white.opacity(0.7))
            Spacer(minLength: 16)
            Text(value)
                .fontWeight(.semibold)
                .foregroundStyle(warn ? .orange : .white)
        }
    }

    private func format(_ value: Double, _ spec: String) -> String {
        guard value.isFinite else { return "—" }
        return String(format: spec, value)
    }
}

#Preview {
    StatsOverlayView(
        stats: SessionStats(
            video: StreamerStats(packetsSent: 1200, bytesSent: 900_000, sendErrors: 2, state: .ready, port: 27015),
            framesCaptured: 300,
            framesEncoded: 298,
            measuredFPS: 29.7,
            videoBitrateBps: 5_800_000,
            framesDropped: 0,
            sendErrors: 2
        )
    )
    .padding()
    .background(.gray)
}
