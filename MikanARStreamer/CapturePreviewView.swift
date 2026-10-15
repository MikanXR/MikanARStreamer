import AVFoundation
import SwiftUI
import UIKit

/// A capture full screen: the plate image of a still photo, the looping movie
/// of a still or track camera, and the marker image behind a switch at the
/// bottom. A tap anywhere else goes back to the list.
///
/// The images are decoded from the archive's bytes the way the thumbnails are.
/// The movie plays in place through ``ArchiveMemberResourceLoader``, so nothing
/// is copied out of the archive. The player draws through a bare player layer
/// rather than `VideoPlayer`, whose transport controls would take the taps
/// that are meant to dismiss.
struct CapturePreviewView: View {
    let capture: Capture
    let onDismiss: () -> Void

    private enum Shown: String, CaseIterable, Identifiable {
        case main
        case marker
        var id: String { rawValue }
    }

    @State private var shown = Shown.main
    @State private var content: Content?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let content {
                media(content)
            } else if let failure {
                Text(failure)
                    .foregroundStyle(.white)
                    .padding()
            } else {
                ProgressView()
                    .tint(.white)
            }

            VStack {
                Spacer()
                if content?.markerImage != nil {
                    Picker("Shown", selection: $shown) {
                        Text(mainLabel).tag(Shown.main)
                        Text("Marker").tag(Shown.marker)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                    .padding(.bottom, 16)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onDismiss)
        .statusBarHidden()
        .task { await load() }
        .onDisappear { content?.player?.pause() }
        .onChange(of: shown) { newValue in
            // The movie keeps its place while the marker is shown
            if newValue == .main { content?.player?.play() } else { content?.player?.pause() }
        }
    }

    private var mainLabel: String {
        capture.kind == .stillphoto ? "Plate" : "Movie"
    }

    @ViewBuilder
    private func media(_ content: Content) -> some View {
        switch shown {
        case .marker:
            if let image = content.markerImage {
                fitted(image)
            }
        case .main:
            if let player = content.player {
                PlayerLayerView(player: player)
                    .ignoresSafeArea()
            } else if let image = content.mainImage {
                fitted(image)
            }
        }
    }

    private func fitted(_ image: UIImage) -> some View {
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .ignoresSafeArea()
    }

    // MARK: - Loading

    /// What the preview shows: decoded images, and for a movie kind the player
    /// with the loader and looper it depends on. Built on the main actor from
    /// what the detached read produced.
    private struct Content {
        var mainImage: UIImage?
        var markerImage: UIImage?
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
        var loader: ArchiveMemberResourceLoader?
    }

    private func load() async {
        let url = capture.url
        let manifest = capture.manifest
        let read = await Task.detached(priority: .userInitiated) { () -> (UIImage?, UIImage?, CaptureArchiveMember?)? in
            guard let reader = try? CaptureArchiveReader(url: url) else { return nil }
            func image(_ role: CaptureMemberRole) -> UIImage? {
                guard let member = reader.member(for: role, in: manifest),
                      let data = try? reader.readMember(member) else { return nil }
                return UIImage(data: data)
            }
            return (image(.plateImage), image(.markerImage), reader.member(for: .movie, in: manifest))
        }.value

        guard let (plate, marker, movie) = read else {
            failure = "Could not open \(capture.name)."
            return
        }

        var built = Content(mainImage: plate, markerImage: marker)
        if let movie {
            do {
                let loader = try ArchiveMemberResourceLoader(archiveURL: url, member: movie)
                let item = AVPlayerItem(asset: loader.makeAsset())
                let player = AVQueuePlayer()
                player.isMuted = true
                built.looper = AVPlayerLooper(player: player, templateItem: item)
                built.player = player
                built.loader = loader
                player.play()
            } catch {
                failure = "Could not open the movie: \(error.localizedDescription)"
                return
            }
        } else if plate == nil, marker == nil {
            failure = "\(capture.name) has no image to show."
            return
        }
        content = built
    }
}

// MARK: - Player layer

/// An `AVPlayerLayer` in a view, fitted to its bounds, with no controls.
private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerHostView, context: Context) {
        uiView.playerLayer.player = player
    }
}

private final class PlayerHostView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
