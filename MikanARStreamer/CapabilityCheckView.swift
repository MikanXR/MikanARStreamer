import SwiftUI

struct CapabilityCheckView: View {
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.red)

            Text("LiDAR Not Available")
                .font(.title.bold())

            Text("This device does not support LiDAR depth capture.")
                .multilineTextAlignment(.center)
                .font(.body)
                .foregroundStyle(.secondary)
                .padding(.horizontal)

            Text("An iPhone with a LiDAR scanner and iOS 16 or later is required.")
                .multilineTextAlignment(.center)
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .padding(.horizontal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial)
    }
}

#Preview {
    CapabilityCheckView()
}
