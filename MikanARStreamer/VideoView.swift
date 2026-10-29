import SwiftUI
import UIKit

/// The app's main screen: a live camera feed with the session controls overlaid.
///
/// This view owns the camera's lifetime. `StreamingSession` no longer starts AR
/// capture when streaming starts, so the preview runs from the moment this view
/// appears and streaming is only attached and detached on top of it.
struct VideoView: View {
    @ObservedObject var session: StreamingSession
    @ObservedObject var flow: CaptureFlowSession
    @ObservedObject var monitor: AlignmentMonitor
    @ObservedObject var returnFeed: ReturnFeedReceiver

    @EnvironmentObject private var appState: AppState

    @AppStorage(SettingsKey.host) private var host: String = SettingsDefault.host
    @AppStorage(SettingsKey.basePort) private var basePort: Int = SettingsDefault.basePort
    @AppStorage(SettingsKey.uploadPort) private var uploadPort: Int = SettingsDefault.uploadPort
    @AppStorage(SettingsKey.bitrate) private var bitrate: BitratePreset = SettingsDefault.bitrate
    @AppStorage(SettingsKey.fps) private var fps: TargetFPS = SettingsDefault.fps
    @AppStorage(SettingsKey.configured) private var configured: Bool = SettingsDefault.configured
    @AppStorage(SettingsKey.showFeaturePoints) private var showFeaturePoints: Bool =
        SettingsDefault.showFeaturePoints
    @AppStorage(SettingsKey.showStatistics) private var showStatistics: Bool = SettingsDefault.showStatistics
    @AppStorage(SettingsKey.captureMode) private var captureMode: CaptureMode = SettingsDefault.captureMode
    @AppStorage(SettingsKey.returnFeed) private var returnFeedEnabled: Bool = SettingsDefault.returnFeed
    @AppStorage(SettingsKey.returnFeedPort) private var returnFeedPort: Int = SettingsDefault.returnFeedPort
    @AppStorage(SettingsKey.fusion) private var fusionEnabled: Bool = SettingsDefault.fusion
    @AppStorage(SettingsKey.fusionMesh) private var fusionMesh: Bool = SettingsDefault.fusionMesh
    @AppStorage(SettingsKey.fusionPreset) private var fusionPreset: FusionPreset = SettingsDefault.fusionPreset

    /// The return feed is up over the camera. Reset whenever the feed stops.
    @State private var showReturnFeed = false

    @State private var showSettings = false
    @State private var showCaptures = false
    @State private var showPermissionAlert = false
    /// Guards autostart so it runs at most once per launch, since a view's task
    /// can re-run when the view is recreated.
    @State private var hasAutostarted = false

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    private var isLandscape: Bool { verticalSizeClass == .compact }

    /// Displayed width-over-height of the camera feed. ARKit reports the sensor's
    /// resolution in its own landscape orientation and ARSCNView rotates the feed
    /// to match the interface, so the ratio inverts in portrait.
    private var previewAspectRatio: CGFloat {
        let resolution = session.previewImageResolution
        guard resolution.width > 0, resolution.height > 0 else { return 4.0 / 3.0 }
        return isLandscape
            ? resolution.width / resolution.height
            : resolution.height / resolution.width
    }

    /// Whether a streaming session is active (connecting or streaming).
    private var isStreaming: Bool {
        switch session.connectionStatus {
        case .connecting, .ready: return true
        case .stopped, .failed: return false
        }
    }

    /// Whether the capture frames have a live consumer, streaming or a flow,
    /// which is what locks the mode picker.
    private var isActive: Bool {
        isStreaming || flow.state.isActive
    }

    /// A Track Camera take fuses its depth live
    private var fusionWanted: Bool {
        fusionEnabled && captureMode == .trackCamera && session.supportsSceneDepth
    }

    /// Whether this launch asked to start streaming without a tap, set by
    /// `-autostart 1` on the command line. UserDefaults exposes launch arguments
    /// through its argument domain, which is also why the persisted settings can
    /// be overridden the same way, so an automation host can drive a whole run:
    ///
    ///     -settings.host 192.168.1.80 -settings.basePort 27015 -autostart 1
    ///
    /// The override lasts only for that launch and does not rewrite what is
    /// stored, so it cannot silently change the settings shown next time. This
    /// lives here rather than in the settings screen because the video view is
    /// the root now, and settings may never be presented at all.
    private var autostartRequested: Bool {
        UserDefaults.standard.bool(forKey: "autostart")
    }

    var body: some View {
        ZStack {
            // Sized to the camera's own shape rather than the screen's. ARSCNView
            // fills its bounds with the feed, so a full-screen view on a 19.5:9
            // phone crops a 4:3 sensor image top and bottom; giving the view the
            // feed's aspect ratio makes fill and fit the same thing, and the black
            // behind it becomes the letterbox.
            //
            // The frame is taken from a GeometryReader that ignores the safe area,
            // so the feed is both full size and actually centred on the screen.
            // Relying on the layout system's own centring gets one or the other:
            // inside the safe area it is centred but shrunk by the home-indicator
            // inset, and merely bleeding out of it restores the size while leaving
            // the image 13pt off centre, because the landscape notch inset is on
            // one side only. The status bar stays a plain ZStack child, because it
            // does want to keep clear of the notch.
            GeometryReader { geometry in
                CameraPreviewView(
                    session: session.arSession(),
                    showFeaturePoints: showFeaturePoints,
                    showStatistics: showStatistics,
                    overlayNode: session.fusion.overlay.node
                )
                .aspectRatio(previewAspectRatio, contentMode: .fit)
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .background(Color.black)
            .ignoresSafeArea()

            // Laid over the camera rather than replacing it, so the ARSCNView keeps its
            // session and nothing restarts when the operator swaps back
            if showReturnFeed && returnFeed.isActive {
                ReturnFeedView(displayLayer: returnFeed.decoder.displayLayer)
                    .background(Color.black)
                    .ignoresSafeArea()
            }

            controlsOverlay

            if isStreaming && showStatistics {
                telemetryOverlay
            }

        }
        .task {
            // Reachable by the editor whenever the app is up, not only while
            // streaming. Its listener is off by default, so this usually just
            // retries quietly in the background and costs nothing.
            session.connectDebugChannel(host: host)
            appState.connectEditorClient(host: host)
            applyFusion()
            startPreview()

            // Autostart deliberately runs even when settings have never been
            // saved: an automation launch passes host and port as arguments and
            // would otherwise sit behind the first-run settings sheet forever.
            guard autostartRequested, !hasAutostarted, !isActive else { return }
            hasAutostarted = true
            toggleConnection()
        }
        .onChange(of: scenePhase) { newPhase in
            // The app stops capture when it resigns active (ARKit cannot run
            // backgrounded), and the task above runs only once per launch, so
            // without this the preview stays frozen on its last frame after a
            // trip out of the app. Only resumes an already-granted camera: the
            // permission prompt itself makes the app inactive, and its answer
            // is handled by startPreview's own completion.
            guard newPhase == .active,
                  ARCaptureController.cameraAuthorization() == .authorized else { return }
            session.startCapture()
        }
        .onChange(of: session.connectionStatus) { status in
            // The alignment prompt lives and dies with the stream, whichever
            // way the stream ends: a tap, a failure, or the app backgrounding
            switch status {
            case .connecting, .ready: break
            case .stopped, .failed:
                monitor.stop()
                returnFeed.stop()
                showReturnFeed = false
            }
        }
        .onChange(of: host) { newValue in
            // Follow the editor when it moves, rather than staying pointed at
            // the old address until the connection happens to drop.
            session.connectDebugChannel(host: newValue)
            appState.connectEditorClient(host: newValue)
        }
        .onChange(of: fusionWanted) { _ in applyFusion() }
        .onChange(of: fusionPreset) { _ in applyFusion() }
        .onChange(of: fusionMesh) { visible in session.fusion.overlay.isVisible = visible }
        .onChange(of: fps) { newValue in
            // ARKit pins a capture format when the session runs, so a rate change
            // only reaches the camera by re-running the configuration. The
            // single-parameter form is the one available on the iOS 16
            // deployment target.
            session.updatePreviewFPS(newValue.rawValue)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(session: session, onDone: {
                configured = true
                showSettings = false
            })
        }
        .sheet(isPresented: $showCaptures) {
            CapturesView(
                uploader: session.uploader,
                host: host,
                port: uploadPort,
                onDone: { showCaptures = false }
            )
        }
        .alert("Camera Access Needed", isPresented: $showPermissionAlert) {
            Button("Open Settings") { openAppSettings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Mikan AR Streamer needs camera access to capture the AR scene. "
                 + "Enable it in Settings, then try connecting again.")
        }
    }

    // MARK: - Overlays

    /// The status bar along the long edge, with the mode's prompt beside it:
    /// under the bar in portrait, in the top-left corner in landscape where
    /// the bar is a rail down the right.
    private var controlsOverlay: some View {
        let bar = StatusBarView(
            mode: captureMode,
            modeLocked: isActive || session.recordingState == .finishing,
            status: session.connectionStatus,
            recordingState: session.recordingState,
            flowState: flow.state,
            lastCaptureName: session.lastCaptureName,
            isStreaming: isStreaming,
            returnFeedActive: returnFeed.isActive,
            showingReturnFeed: showReturnFeed,
            onToggleReturnFeed: { showReturnFeed.toggle() },
            fusionActive: fusionWanted,
            showingMesh: fusionMesh,
            onToggleMesh: { fusionMesh.toggle() },
            onSettings: { showSettings = true },
            onCaptures: { showCaptures = true },
            onSelectMode: { captureMode = $0 },
            onPrimaryAction: primaryAction
        )

        return Group {
            if isLandscape {
                HStack(alignment: .top) {
                    VStack(alignment: .leading) {
                        prompt
                        Spacer()
                    }
                    Spacer()
                    bar
                }
            } else {
                VStack {
                    bar
                    prompt
                    Spacer()
                }
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var prompt: some View {
        if captureMode == .stream {
            if monitor.showsPrompt {
                AlignmentPromptView(state: monitor.state, onDismiss: { monitor.dismissed = true })
            }
        } else if flow.state.isActive || flow.state.notice != nil {
            CaptureFlowPromptView(
                state: flow.state,
                onAction: { flow.advance() },
                onCancel: { flow.cancel() },
                onDismissNotice: { flow.clearNotice() }
            )
        }
    }

    private var telemetryOverlay: some View {
        VStack {
            Spacer()
            HStack {
                // Width-limited so it cannot reach across into the status bar.
                // The rows inside put a Spacer between label and value, so left
                // unconstrained this panel grows to the full width of the screen
                // and swallows the controls, including pause.
                StatsOverlayView(stats: session.stats, returnFeed: returnFeed.state)
                    .frame(maxWidth: 300, alignment: .leading)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        // Clear ARKit's own statistics strip. SceneKit draws it at a fixed height
        // across the bottom of the view and exposes no way to resize or move it,
        // so the only way for both to be readable is to sit above it.
        .padding(.bottom, Self.arkitStatisticsBarHeight + 12)
    }

    /// Measured from a device capture: SceneKit's statistics HUD is a fixed strip
    /// along the bottom edge, roughly this tall in points regardless of content.
    private static let arkitStatisticsBarHeight: CGFloat = 40

    // MARK: - Lifecycle

    /// Bring up the live preview, requesting camera access if it has not been
    /// asked for yet. ARKit fails silently without it, so an unauthorized start
    /// would leave a black screen with no explanation.
    private func startPreview() {
        switch ARCaptureController.cameraAuthorization() {
        case .authorized:
            session.startCapture()
            presentSettingsOnFirstRun()
        case .notDetermined:
            ARCaptureController.requestCameraAccess { granted in
                if granted {
                    session.startCapture()
                    presentSettingsOnFirstRun()
                } else {
                    showPermissionAlert = true
                }
            }
        case .denied:
            showPermissionAlert = true
        }
    }

    /// Offer settings once, after the preview is up so the sheet appears over a
    /// live feed rather than a black screen. Skipped for automation launches,
    /// which supply their configuration as arguments.
    private func presentSettingsOnFirstRun() {
        guard !configured, !autostartRequested else { return }
        showSettings = true
    }

    // MARK: - Actions

    /// The mode's one action: connect or disconnect in stream mode, otherwise
    /// start the mode's flow and then walk its steps.
    private func primaryAction() {
        guard let kind = captureMode.archiveKind else {
            toggleConnection()
            return
        }

        if flow.state.isActive {
            flow.advance()
        } else {
            session.startCapture()
            flow.start(kind: kind, bitrate: bitrate.bitsPerSecond(forFPS: fps.rawValue), fps: fps.rawValue)
        }
    }

    private func toggleConnection() {
        if isActive {
            session.stop()
            return
        }

        // Capture may not be running yet if permission was only just granted, and
        // streaming without it would report a healthy session delivering nothing.
        session.startCapture()

        guard AppSettings.isValidHost(host) else {
            showSettings = true
            return
        }

        let settings = AppSettings(host: host, basePort: basePort, bitrate: bitrate, fps: fps)
        session.start(config: settings.streamingConfig)
        monitor.start(basePort: basePort)
        if returnFeedEnabled {
            returnFeed.start(port: returnFeedPort)
        }
    }

    /// Match the live fusion of the takes to the mode and the settings
    private func applyFusion() {
        session.fusion.overlay.isVisible = fusionMesh
        session.setFusion(fusionWanted, settings: fusionPreset.settings)
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
