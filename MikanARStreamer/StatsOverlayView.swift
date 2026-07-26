import SwiftUI

/// Compact on-screen telemetry for debugging a live session (Ticket A13).
///
/// Renders the rolling metrics sampled at ~2 Hz by ``StreamingSession`` — measured
/// FPS, video bitrate, RVL compression ratio, depth-nil count, and UDP send errors —
/// plus per-frame counters. Designed to sit as an overlay/card over any live view.
struct StatsOverlayView: View {
    let stats: SessionStats

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("FPS", format(stats.measuredFPS, "%.1f"))
            row("Video", "\(format(stats.videoBitrateBps / 1_000_000, "%.2f")) Mbps")
            row("Depth RVL", stats.rvlCompressionRatio > 0
                ? "\(format(stats.rvlCompressionRatio, "%.2f"))×"
                : "—")
            row("Frames", "\(stats.framesCaptured) cap / \(stats.framesEncoded) enc")
            row("Depth nil", "\(stats.depthNilCount)")
            row("Dropped", "\(stats.framesDropped)", warn: stats.framesDropped > 0)
            row("Send errors", "\(stats.sendErrors)", warn: stats.sendErrors > 0)
        }
        .font(.system(.caption, design: .monospaced))
        .padding(10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.white)
    }

    // MARK: - Helpers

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
            video: StreamerStats(packetsSent: 1200, bytesSent: 900_000, sendErrors: 0, state: .ready, port: 27015),
            depth: StreamerStats(packetsSent: 300, bytesSent: 120_000, sendErrors: 0, state: .ready, port: 27016),
            pose: StreamerStats(packetsSent: 300, bytesSent: 30_000, sendErrors: 2, state: .ready, port: 27017),
            matte: StreamerStats(packetsSent: 300, bytesSent: 60_000, sendErrors: 0, state: .ready, port: 27018),
            framesCaptured: 300,
            framesEncoded: 298,
            measuredFPS: 29.7,
            videoBitrateBps: 5_800_000,
            rvlCompressionRatio: 2.4,
            depthNilCount: 3,
            framesDropped: 0,
            sendErrors: 2
        )
    )
    .padding()
    .background(.gray)
}
