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
///
/// A row's thumbnail opens the capture full screen (``CapturePreviewView``),
/// except while that capture's upload is queued or in flight: the two are both
/// reads of the one file and would coexist, but the transfer is left alone
/// rather than shared.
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
    /// The capture shown full screen.
    @State private var previewing: Capture?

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
                Text("A capture holds its media, marker image, and tracks in one file.")
            }
            .onAppear { reload() }
        }
        .fullScreenCover(item: $previewing) { capture in
            CapturePreviewView(capture: capture, onDismiss: { previewing = nil })
        }
    }

    // MARK: - List

    private var captureList: some View {
        List(selection: $selection) {
            Section {
                ForEach(captures) { capture in
                    CaptureRow(
                        capture: capture,
                        state: uploader.states[capture.url] ?? .idle,
                        cache: cache,
                        showsUploadButton: !isSelecting,
                        onUpload: { uploader.upload([capture], host: host, port: port) },
                        onPreview: { previewing = capture }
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
            Text("Captures appear here once a flow completes.")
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
        captures.filter { selection.contains($0.url) }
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
            selection.remove(capture.url)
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
    let onPreview: () -> Void

    @State private var thumbnail: UIImage?
    @State private var duration: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // The thumbnail is the preview's tap target, but not while the
            // row's tap is the selection, and not while the file is uploading
            Button(action: onPreview) {
                thumbnailView
            }
            .buttonStyle(.borderless)
            .disabled(!showsUploadButton || isInFlight)
            .accessibilityLabel("Preview \(capture.name)")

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
        .task(id: capture.url) {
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
                Image(systemName: capture.kind == .stillphoto ? "photo" : "film")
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

            Text(capture.kind.label)
                .font(.caption2)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.2), in: Capsule())

            if capture.isInterrupted {
                Text("Interrupted")
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.25), in: Capsule())
                    .accessibilityLabel("Stopped because the camera moved")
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
/// take's image would be decoded again every time its row came back into view.
/// The thumbnail is the plate image, else the marker image, read straight out
/// of the archive. The duration comes from the movie's pose track, so only a
/// track camera shows one: the movie itself sits inside the archive where
/// AVFoundation cannot open it. Main-actor confined because that is where the
/// rows read it from.
@MainActor
final class CaptureThumbnailCache: ObservableObject {
    private var images: [URL: UIImage] = [:]
    private var durations: [URL: Double] = [:]

    func image(for capture: Capture) async -> UIImage? {
        if let cached = images[capture.url] { return cached }

        let url = capture.url
        let manifest = capture.manifest
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let reader = try? CaptureArchiveReader(url: url) else { return nil }
            for role in [CaptureMemberRole.plateImage, .markerImage] {
                guard let member = reader.member(for: role, in: manifest),
                      let data = try? reader.readMember(member),
                      let image = UIImage(data: data) else { continue }
                return await image.byPreparingThumbnail(ofSize: CGSize(width: 192, height: 144))
            }
            return nil
        }.value

        if let image { images[capture.url] = image }
        return image
    }

    /// Movie length in seconds from the movie's pose track, or nil without one.
    func duration(for capture: Capture) async -> Double? {
        if let cached = durations[capture.url] { return cached }

        let url = capture.url
        let manifest = capture.manifest
        let seconds = await Task.detached(priority: .utility) { () -> Double? in
            guard let reader = try? CaptureArchiveReader(url: url),
                  let member = reader.member(for: .moviePose, in: manifest),
                  let data = try? reader.readMember(member),
                  let track = try? JSONDecoder().decode(PoseTrack.self, from: data),
                  let last = track.frames.map(\.timeUs).max() else { return nil }
            return Double(last) / 1_000_000
        }.value

        if let seconds { durations[capture.url] = seconds }
        return seconds
    }
}
