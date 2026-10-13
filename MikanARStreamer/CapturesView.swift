import AVFoundation
import SwiftUI
import UIKit

/// The captures already on the phone, with a way to send them to MikanXR.
///
/// Presented as a sheet over the live video rather than as a screen of its own,
/// for the same reason settings is: the camera keeps running underneath, and a
/// take can be reviewed and pushed without leaving the capture screen.
///
/// Upload and delete are offered twice over: an upload button on every row plus
/// swipe to delete, and toolbar actions on a multi-selection. Pushing one take
/// after shooting it is the common case and wants one tap; clearing a session's
/// worth of files is the other case and wants multi-select.
///
/// Selection mode is a plain toggle that drives the list's edit mode directly,
/// rather than `EditButton`. `EditButton` reads the edit-mode binding from the
/// environment, and inside a sheet's navigation stack that binding did not reach
/// it on device, which left the button doing nothing.
struct CapturesView: View {
    @ObservedObject var uploader: CaptureUploader

    /// Where uploads go. Owned by the settings screen, passed in so this view
    /// has no persisted state of its own.
    let host: String
    let port: Int

    let onDone: () -> Void

    @StateObject private var cache = CaptureThumbnailCache()

    @State private var captures: [Capture] = []
    @State private var selection = Set<URL>()
    @State private var isSelecting = false
    /// What the confirmation dialog is about to delete.
    @State private var pendingDeletion: [Capture] = []
    @State private var confirmingDelete = false

    var body: some View {
        NavigationStack {
            Group {
                if captures.isEmpty {
                    emptyState
                } else {
                    captureList
                }
            }
            .navigationTitle("Captures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !captures.isEmpty {
                        Button(isSelecting ? "Cancel" : "Select") {
                            isSelecting.toggle()
                            if !isSelecting {
                                selection.removeAll()
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDone)
                        .fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if isSelecting {
                        Button {
                            uploader.upload(selectedCaptures(), host: host, port: port)
                            selection.removeAll()
                            isSelecting = false
                        } label: {
                            Label("Upload Selected", systemImage: "arrow.up.circle")
                        }
                        .disabled(selection.isEmpty)

                        Spacer()

                        Button(role: .destructive) {
                            pendingDeletion = selectedCaptures()
                            confirmingDelete = true
                        } label: {
                            Label("Delete Selected", systemImage: "trash")
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
            .confirmationDialog(
                deletionPrompt,
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { deletePending() }
                Button("Cancel", role: .cancel) { pendingDeletion = [] }
            } message: {
                Text("The pose track beside each file is deleted too.")
            }
            .onAppear { reload() }
        }
    }

    // MARK: - List

    private var captureList: some View {
        List(selection: $selection) {
            Section {
                ForEach(captures) { capture in
                    CaptureRow(
                        capture: capture,
                        state: uploader.states[capture.mediaURL] ?? .idle,
                        cache: cache,
                        showsUploadButton: !isSelecting,
                        onUpload: { uploader.upload([capture], host: host, port: port) }
                    )
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            pendingDeletion = [capture]
                            confirmingDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text("Uploads to \(host):\(port). Swipe a row left to delete it, or tap Select for several at once.")
            }
        }
        .environment(\.editMode, .constant(isSelecting ? .active : .inactive))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "photo.stack")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Captures")
                .font(.headline)
            Text("Photos and recordings appear here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private var deletionPrompt: String {
        pendingDeletion.count == 1
            ? "Delete \(pendingDeletion[0].name)?"
            : "Delete \(pendingDeletion.count) captures?"
    }

    private func selectedCaptures() -> [Capture] {
        captures.filter { selection.contains($0.mediaURL) }
    }

    private func deletePending() {
        isSelecting = false
        for capture in pendingDeletion {
            do {
                try CaptureStore.delete(capture)
            } catch {
                DebugLog.warning(
                    "CapturesView",
                    "Could not delete \(capture.name): \(error.localizedDescription)")
            }
            selection.remove(capture.mediaURL)
        }
        pendingDeletion = []
        reload()
    }

    private func reload() {
        captures = CaptureStore.listCaptures()
    }
}

// MARK: - Row

private struct CaptureRow: View {
    let capture: Capture
    let state: UploadState
    let cache: CaptureThumbnailCache
    /// Hidden while selecting, when the row's tap is the selection itself.
    let showsUploadButton: Bool
    let onUpload: () -> Void

    @State private var thumbnail: UIImage?
    @State private var duration: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            thumbnailView

            VStack(alignment: .leading, spacing: 3) {
                titleLine

                Text(detailLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                stateView
            }

            Spacer(minLength: 0)

            if showsUploadButton {
                Button(action: onUpload) {
                    Image(systemName: "arrow.up.circle")
                        .font(.title2)
                }
                // Borderless so the tap is the button's, not the whole row's
                .buttonStyle(.borderless)
                .disabled(isInFlight)
                .accessibilityLabel("Upload \(capture.name)")
            }
        }
        .padding(.vertical, 2)
        .task(id: capture.mediaURL) {
            thumbnail = await cache.image(for: capture)
            duration = await cache.duration(for: capture)
        }
    }

    private var isInFlight: Bool {
        switch state {
        case .queued, .uploading: return true
        default: return false
        }
    }

    @ViewBuilder
    private var thumbnailView: some View {
        ZStack {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.secondary.opacity(0.15)
                Image(systemName: capture.kind == .movie ? "film" : "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var titleLine: some View {
        HStack(spacing: 6) {
            Text(capture.takeName)
                .lineLimit(1)
                .truncationMode(.middle)

            if capture.isMarker {
                Text("Marker")
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.25), in: Capsule())
            }

            if capture.sidecarURL != nil {
                Image(systemName: "waveform.path")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Has pose track")
            }

            if capture.hasDepth {
                Image(systemName: "cube.transparent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Has depth track")
            }
        }
    }

    private var detailLine: String {
        var parts = [
            capture.createdAt.formatted(date: .abbreviated, time: .shortened),
            ByteCountFormatter.string(fromByteCount: capture.byteCount, countStyle: .file)
        ]
        if let duration {
            parts.append(String(format: "%.1fs", duration))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var stateView: some View {
        switch state {
        case .idle:
            EmptyView()
        case .queued:
            Text("Queued")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .uploading(let fraction):
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .frame(maxWidth: 180)
        case .done(let storedPath):
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(storedPath)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }
}

// MARK: - Thumbnails

/// Decoded thumbnails and movie durations, kept alive for the sheet's lifetime.
///
/// Rows load lazily and are recycled as the list scrolls, so without a cache a
/// take's first frame would be decoded again every time its row came back into
/// view. Main-actor confined because that is where the rows read it from.
@MainActor
final class CaptureThumbnailCache: ObservableObject {
    private var images: [URL: UIImage] = [:]
    private var durations: [URL: Double] = [:]

    func image(for capture: Capture) async -> UIImage? {
        if let cached = images[capture.mediaURL] { return cached }

        let image: UIImage?
        switch capture.kind {
        case .photo: image = await Self.photoThumbnail(capture.mediaURL)
        case .movie: image = await Self.movieThumbnail(capture.mediaURL)
        }

        if let image { images[capture.mediaURL] = image }
        return image
    }

    /// Movie length in seconds, or nil for a photo or an unreadable file.
    func duration(for capture: Capture) async -> Double? {
        guard capture.kind == .movie else { return nil }
        if let cached = durations[capture.mediaURL] { return cached }

        let asset = AVURLAsset(url: capture.mediaURL)
        guard let time = try? await asset.load(.duration) else { return nil }

        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds >= 0 else { return nil }

        durations[capture.mediaURL] = seconds
        return seconds
    }

    private static func photoThumbnail(_ url: URL) async -> UIImage? {
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        return await image.byPreparingThumbnail(ofSize: CGSize(width: 192, height: 144))
    }

    private static func movieThumbnail(_ url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)

        guard let frame = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: frame.image)
    }
}
