# MikanARStreamer

> MikanXR iPhone companion app — streams H.264 video and frame-exact camera pose to [MikanXR](https://github.com/MikanXR) over UDP.

<!-- Badge placeholders — replace with live CI/release badges -->
![Platform](https://img.shields.io/badge/platform-iOS%2016%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6.0-orange)
![Build](https://img.shields.io/badge/build-passing-brightgreen)
![License](https://img.shields.io/badge/license-MIT-green)

MikanARStreamer turns an iPhone into a real-time capture source for MikanXR mixed-reality compositing. Each captured AR frame's hardware-encoded H.264 color video and camera pose + intrinsics travel together as a single UDP RTP stream — pose is embedded directly in each packet's own header extension, so video and pose arrive as one unit with no separate channel or correlation step needed.
>
> The app previously also streamed LiDAR depth (RVL-compressed) and a person-segmentation matte for depth-upsampled occlusion compositing on the Mikan side. That pipeline proved too noisy to be useful in practice and has been removed; camera pose tracking is the part that remains valuable.

---

## Features

- **Hardware H.264 video** — ARKit color frames encoded via `VideoToolbox` (`VTCompressionSession`, real-time, no B-frames) and packetized as RFC 6184 RTP.
- **Frame-exact pose, embedded in the video stream** — camera-to-world transform + intrinsics serialized directly into each RTP packet's own header extension, bypassing composite-time tracking sampling on the Mikan side with no separate pose channel.
- **In-app configuration** — host, base port, bitrate preset, target FPS, persisted across launches.
- **A client of the editor** — the app connects to MikanXR's client API websocket as `Mikan-1` (JSON-RPC 2.0) whenever it knows the editor's host, introduces itself with `InitClientRequest`, and follows the editor's alignment of its stream through a request and an event rather than polling.
- **Return feed** — while streaming, the editor sends its composited output back as H.264 RTP over UDP (`SetCompositorReturnFeed`); the app decodes it on an `AVSampleBufferDisplayLayer` and a status bar button swaps the screen between the live camera and the composite, so the person framing the shot sees the virtual elements in place.
- **Live telemetry overlay** — measured FPS, video bitrate, dropped-frame and send-error counters (sampled at ~2 Hz).
- **Lifecycle-aware** — stops cleanly on backgrounding, manages the idle timer, and gracefully handles missing camera permission or non-LiDAR devices.
- **Standalone test receiver** — a dependency-free Python tool validates the full output without a running Mikan instance.

---

## Prerequisites & System Requirements

### Device (runtime)
| Requirement | Detail |
|---|---|
| Hardware | iPhone/iPad **with a LiDAR scanner** (iPhone 12 Pro or later Pro/Pro Max, iPad Pro 2020+) |
| OS | **iOS 16.0+** |
| Permissions | Camera access (`NSCameraUsageDescription`) |
| Network | Same LAN as the MikanXR host (UDP must not be firewalled) |

> The app runs a capability check on launch and shows a blocking error screen on non-LiDAR devices and the Simulator.

### Development
| Tool | Version |
|---|---|
| Xcode | **16.0+** |
| Swift | **6.0** |
| macOS | Ventura 13+ (or per your Xcode 16 requirement) |
| Apple Developer account | Required for on-device deployment (code signing) |

### Test receiver (optional dev tool)
- **Python 3.8+** (standard library only — no `pip install` needed)
- **FFmpeg / `ffplay`** (optional, only for the live video preview)

---

## Installation & Setup

### 1. Clone

```bash
git clone https://github.com/brendanwalker/MikanARStreamer.git
cd MikanARStreamer
```

### 2. Build & run the iOS app

Open in Xcode:

```bash
open MikanARStreamer.xcodeproj
```

Then select your LiDAR device as the run destination and press **⌘R**.

Or build from the command line (set your signing team — see [Configuration](#configuration)):

```bash
xcodebuild build \
  -project MikanARStreamer.xcodeproj \
  -scheme MikanARStreamer \
  -destination 'generic/platform=iOS' \
  -configuration Debug \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID
```

### 3. Run the test receiver (optional — no Mikan required)

There is **no separate backend service** to install; the receiver is a single self-contained script used to verify the phone's output:

```bash
python3 tools/test_receiver.py --base-port 27015
```

---

## Configuration

> Configuration happens in two places: the in-app Settings screen (runtime) and Xcode build settings (build-time signing).

### Runtime settings (in-app, persisted via `@AppStorage`)

Set these on the app's **Settings** screen; they persist across launches and cannot be changed while a session is active.

| Setting | Key | Default | Notes |
|---|---|---|---|
| Mikan host | `settings.host` | `192.168.1.100` | Validated as IPv4 or hostname |
| Base port | `settings.basePort` | `27015` | video RTP port; pose rides inside that same stream |
| Bitrate | `settings.bitrate` | `medium` | Low = 2 Mbps · Medium = 6 Mbps · High = 12 Mbps |
| Target FPS | `settings.fps` | `30` | 15 / 30 / 60, also the recording rate |
| Capture mode | `settings.captureMode` | `stream` | `photo` / `video` / `stream` |
| MikanXR HTTP port | `settings.uploadPort` | `8090` | Port of MikanXR's HTTP server, used by the Captures panel |
| MikanXR API port | `settings.websocketPort` | `8080` | Port of MikanXR's client API websocket, which the app connects to as a client |
| Return feed from MikanXR | `settings.returnFeed` | off | Receive the editor's composited output while streaming |
| Return feed port | `settings.returnFeedPort` | `5004` | UDP port the return feed arrives on |
| Live mesh | `settings.fusion` | on | Fuses a Track Camera take's depth into a mesh while it records, below |
| Show mesh | `settings.fusionMesh` | on | Draws the live mesh over the camera. The status bar's cube button toggles it too |
| Live mesh detail | `settings.fusionPreset` | `tabletop` | MikanXR's occlusion mesh preset: `tabletop` (8 mm voxels) or `room` (1.5 cm) |
| Find MikanXR automatically | `settings.autoDiscover` | on | Finds the editor through Bonjour (`_mikanxr._tcp`) at launch and on return to the foreground, and fills the host, base port, HTTP port and API port from the service's SRV record and its `arkit` and `ws` TXT keys. The manual fields are disabled while on |

### Build-time configuration

The only "environment" input for a build is the code-signing team, overridable at the command line:

```bash
# Override the signing team without editing project files
xcodebuild ... DEVELOPMENT_TEAM=YOUR_TEAM_ID

# Skip signing entirely (e.g. CI build/test on Simulator)
xcodebuild ... CODE_SIGNING_ALLOWED=NO
```

Bundle identifier: `com.mikanxr.mikanarstreamer`.

---

## Usage Instructions

### Capture modes

The capture screen has four modes, picked with the icons in the control bar. Three are guided captures that each produce one capture archive, and the fourth streams live. Streaming and a capture are exclusive consumers of the camera frames, and the mode is locked while either runs.

| Mode | Steps | Produces |
|---|---|---|
| Still Photo | Marker image, then clean plate | `Documents/take_YYYYMMDD_HHMMSS.stillphoto` |
| Still Camera | Marker image, clean plate, then record until stopped | `Documents/take_YYYYMMDD_HHMMSS.stillcamera` |
| Track Camera | Marker image, then record until stopped, with LiDAR depth on a device that has it | `Documents/take_YYYYMMDD_HHMMSS.trackcamera` |
| Stream | Connect / Disconnect | RTP video with pose to the Mikan host (below) |

A capture is one file: an uncompressed POSIX ustar archive whose first member is a `capture.json` manifest naming the others by role (`plate_image`, `marker_image`, `marker_pose`, `movie`, `movie_pose`, `depth`, `confidence`). MikanXR's `docs/reference/videosources.md` is the authoritative description of the format and of how the editor consumes it. Every phone capture carries its **marker image**, the same shot with MikanXR's origin ArUco marker in frame, and that image's one-frame pose track, which is what lets the editor align the capture to its stage. The manifest's `pose_space` is `arkit_world`, and `session_id` is the ARKit world origin every track in the archive was recorded in.

Starting a capture opens a prompt over the video that walks the steps. The prompt's button and the control bar's primary button do the same thing, and **Cancel** drops the capture. The two still kinds watch the camera against the marker image's pose (1 cm or 0.5 degrees): a Still Photo whose camera moves before the plate restarts at the marker image, and a Still Camera whose camera moves while recording stops and keeps what it has, flagged `interrupted` in the manifest. A limited tracking state counts as unknown rather than as a move. Backgrounding the app mid-recording stops and packs the take, and backgrounding between shots drops it.

Each shot lands in a working directory `Documents/<take>.capture/` and is packed into the archive when the flow completes, after which the directory is removed. A working directory a crash left behind is removed at the next launch, when any loose `.jpg` and `.mp4` takes an earlier build wrote are also packed into archives by the editor's grouping rules, so they can still be uploaded.

A capture is audible as well as visible: the shutter click for an image, and the start and stop tones for a recording.

A Track Camera take also records the LiDAR. For the span of the recording the ARKit session runs with `.sceneDepth` (the raw per-frame depth, not the smoothed variant) and autofocus off so the recorded intrinsics hold still, and each written movie frame's 256x192 depth and confidence maps go to the `depth` and `confidence` members (below). The LiDAR is handed back when the recording finishes. Streaming, the marker image, and the still kinds never use it. A device without LiDAR records video and pose only.

#### Live mesh

While a Track Camera take records on a LiDAR device, the app fuses the take's depth into a mesh and draws it over the camera, so the operator sees the surface MikanXR's occlusion mesh build will make of the take and walks to fix a lumpy or missing side before stopping. It runs MikanXR's own fusion (`docs/reference/occlusion-mesh.md` and `docs/proposals/phone-live-fusion.md` there): the same flying pixel cull, confidence weights, depth range, truncated signed distance average, and marching cubes, on every third frame of the take as the editor fuses it, at the editor's tabletop or room preset. A replay of a real take through it matches the editor's build of that take to a median 0.5 mm. The volume is kept only in blocks of 8 x 8 x 8 voxels near the surfaces seen, at most 25,000 of them (100 MB), the farthest dropped first. Where nothing was seen the mesh stays open rather than closed the way the editor closes an object's unseen back, since a hole is what tells the operator where to walk.

The mesh is extracted twice a second on a queue of its own, from a copy of the regions that changed, so fusion never waits on it. It draws as an opaque grey surface shaded by its facing to the camera, with back faces culled. It starts empty with each take and goes when the take ends. Nothing of it goes into the capture: the editor fuses its own mesh from the take. Frames with limited tracking are skipped.

#### Captures panel

The photo-stack button in the control bar opens **Captures**, a list of every archive on the phone. Each row shows a thumbnail (the plate image, else the marker image), the take name, the kind, when it was shot, its size, a track camera's length, an **Interrupted** badge for a still camera the phone stopped, and a cube icon when the depth members are present. Tap the thumbnail to see the capture full screen: the plate image of a still photo, or the movie of a still or track camera playing in place from inside the archive, with a switch at the bottom for the marker image, and a tap anywhere else to come back. The thumbnail is inert while that capture's upload is queued or in flight. Tap a row's arrow to upload it, swipe it to delete it, or tap **Select** for several at once with **Upload Selected** or **Delete Selected**. Deleting a capture removes the one file.

Upload POSTs the archive to MikanXR's HTTP server at `/assets/upload`, one capture per request into the project's `captures` folder, streamed from disk at this end and to disk at the editor's. Set the destination with the **MikanXR HTTP Port** setting (`8090` by default) and the existing host field, and turn on **Allow connections from other machines** in the editor's HTTP Triggers panel, otherwise the server only answers the loopback address.

As a fallback the files are visible in the Files app and Finder (file sharing is enabled), and `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.mikanxr.mikanarstreamer --source Documents/<name>` pulls one from a script.

Once a capture is in a MikanXR project's `captures` folder, point a File Video Source at it. The editor's Align Camera flow then samples the marker image.

#### Pose track members

The `movie_pose` member of a track camera and the `marker_pose` member of every capture are `mikan-pose-track` JSON, the same fields the RTP extension carries:

```json
{"format": "mikan-pose-track", "version": 2, "session_id": "<UUID per ARKit world origin>",
 "image_width": 1920, "image_height": 1440, "first_capture_timestamp_us": 123456789,
 "depth_width": 256, "depth_height": 192, "depth_unit_mm": 1,
 "frames": [{"time_us": 0, "capture_timestamp_us": 123456789,
             "transform": [16 floats, row-major camera-to-world, raw ARKit world space],
             "fx": 1450.1, "fy": 1450.1, "cx": 960.0, "cy": 720.0}]}
```

`time_us` is relative to the first written frame and matches the movie's presentation times; a pose is only recorded for frames that reached the file. A marker image's track has one frame at zero. A still camera's movie carries no pose track, since the camera does not move.

#### Depth members

A track camera on a LiDAR device also carries `movie.depth.bin` and `movie.conf.bin`. Both are headerless arrays of fixed-size records, one per movie frame, in the same order as the pose track's `frames`, so record `i` is the depth of frame `i` and pose `i`. A depth record is `depth_width * depth_height` little-endian uint16 values in `depth_unit_mm` millimetres (0 where the sensor reported nothing), a confidence record the same count of uint8 values with ARKit's 0 low / 1 medium / 2 high. The three `depth_*` keys appear in the pose track only when the members exist. The depth camera's intrinsics are the frame's colour intrinsics scaled by `depth_width / image_width` and `depth_height / image_height`. A frame that reached the movie before the sensor delivered is a zero record, so the members never fall out of step with the pose track.

### Streaming from the app

1. Launch the app.
2. The app finds MikanXR on its own when the editor's "Allow connections from other machines" is on. Open **Settings** to see the result. To enter the Mikan host IP and base port by hand, turn off **Find MikanXR automatically**.
3. Choose bitrate / FPS as needed.
4. In Stream mode, tap **Connect**. The status indicator transitions **grey → yellow → green** (disconnected → connecting → streaming); the telemetry panel appears while active.
5. Until the editor has aligned the stream to its stage, a prompt over the video says what to do: point the camera at the origin marker, hold still while the editor solves, or wait while the editor picks the stream up. The editor reports this over the client API (`GetVideoSourceAlignment` once, then `MikanVideoSourceAlignmentEvent` on change), so the prompt clears on its own with nobody at the PC. The Settings screen shows the client connection under the destination fields.
6. With **Return feed from MikanXR** on in Settings, the app asks the editor to send its composited output to this device while connected. A button in the status bar swaps the screen between the live camera and the composite, and the telemetry panel's **Return** row shows the received frame rate or "no signal".
7. Tap **Disconnect** to stop.

### Driving a session programmatically

```swift
let session = StreamingSession()

session.start(config: StreamingConfig(
    host: "192.168.1.100",
    basePort: 27015,
    bitrate: 6_000_000,   // bits/sec
    fps: 30
))

// `connectionStatus` and `stats` are @Published for SwiftUI bindings.
// ...
session.stop()
```

### Debug channel commands

The debug channel exists in Debug builds only. A Release build, which is what goes to the App Store, compiles it out and dials nothing.

While MikanXR's ARKit debug channel is listening, `arkit send <command>` reaches the running app and the reply comes back as plain `name value` lines:

| Command | Effect |
|---|---|
| `ping` | Replies `pong` |
| `verbose [on\|off]` | Toggles the per-frame encode trace relay |
| `stats` | Session counters, one per line, including `depthFramesWritten` for the recording in progress |
| `mode [stillphoto\|stillcamera\|trackcamera\|stream]` | Reads or sets the capture mode |
| `flow [state]` | The capture in progress as `kind`, `step`, `busy`, `interrupted`, `depth on\|off`, `lastCapture`, and a `notice` when the flow restarted or stopped early |
| `flow start <stillphoto\|stillcamera\|trackcamera>` | Begins a guided capture and replies with its state |
| `flow advance` | The current step's primary action; replies once the shot is on disk, or once the archive is when the step was the last |
| `flow cancel` | Drops the capture and its working directory |
| `captures list` | One line per capture: `<name> <kind> <bytes> <depth\|-> <interrupted\|->`, or `none` |
| `captures upload <name>` | Queues that capture for upload and replies `queued <name>`; the outcome is logged to the editor |
| `captures delete <name>` | Deletes the capture |
| `fusion [status]` | The live fusion: `active`, `frames` integrated, `dropped`, `blocks`, `megabytes`, `regions`, `triangles`, and the last `integrateMs`, `copyMs` (the fusion queue's share of an extraction pass) and `extractMs` |
| `fusion reset` | Empties the live volume |
| `fusion replay <capture> [tabletop\|room]` | Fuses a stored Track Camera capture at the live cadence on its own queue, to measure what a take costs the phone; replies at once |
| `fusion replay` | The replay's progress, or its result: frames, blocks, megabytes, integration and extraction times, regions, triangles |
| `client [status]` | The editor client's state: `state`, `serverVersion`, `httpPort`, `endpoint`, `clientId`, `initialized`, `localAddress`, `pendingRequests`, `alignment`, and the return feed's `returnFeed`, `returnFeedPort`, `returnFeedPackets`, `returnFeedFrames` |

### Validating output with the test receiver

The wire protocol *is* the API. Point the receiver at the same base port the app is configured with:

```bash
# Count video frame/packet progress and decoded pose frames
python3 tools/test_receiver.py --base-port 27015

# Live H.264 preview (requires ffplay on PATH)
python3 tools/test_receiver.py --base-port 27015 --play

# Dump reassembled Annex-B video to a file
python3 tools/test_receiver.py --base-port 27015 --save-video out.h264

# Print decoded pose (position/intrinsics) for each frame
python3 tools/test_receiver.py --base-port 27015 --verbose-pose
```

Example output (once per second):

```
[t=  3.1s] video: 30 frm / 30 pkt (gaps=0, bad=0) | pose: 30 frm
```

### Wire protocol reference

The iPhone **pushes** UDP to Mikan on a single RTP video stream; pose rides inside that same stream's own per-packet RTP header extension rather than a separate channel.

| Stream | Port | Format |
|---|---|---|
| Video + pose | `basePort + 0` | RTP / RFC 6184 H.264 (PT `96`, SSRC `MIK1`), RFC 5285 two-byte-header extension (profile `0x1000`, element ID `1`) carrying a 100-byte payload: `frameSeq(4B) \| captureTimestampUs(8B) \| transform[16](64B, row-major) \| fx,fy,cx,cy(16B) \| imageWidth,imageHeight(8B)`, all big-endian |

> **Note:** the extension is a fixed 108 bytes on every packet (4-byte generic header + 2-byte element header + 100-byte pose payload + 2 bytes padding) regardless of whether a pose was available for that frame — see `H264RTPPacketizer.makeExtensionPayload`.

---

## Tech Stack & Dependencies

| Layer | Technology |
|---|---|
| Language | Swift 6 |
| UI | SwiftUI |
| Capture | ARKit (`ARWorldTrackingConfiguration`) |
| Video encode | AVFoundation / VideoToolbox (`VTCompressionSession`) |
| Networking | Network.framework (`NWConnection` UDP for video out, `NWListener` UDP for the return feed, websocket for the editor's client API) |
| Dev tooling | Python 3 (stdlib), optional FFmpeg |

**No third-party Swift package or CocoaPods/Carthage dependencies** — the app builds entirely against the Apple SDKs.

### Key components

| File | Responsibility |
|---|---|
| `ARCaptureController.swift` | ARSession capture, FPS throttling, camera authorization |
| `H264Encoder.swift` | VideoToolbox H.264 compression |
| `H264RTPPacketizer.swift` | AVCC → Annex-B, RFC 6184 RTP packetization (single-NAL + FU-A); embeds pose in each packet's RTP header extension |
| `UDPStreamer.swift` | UDP send with connection-state + error tracking |
| `MikanClient.swift` / `MikanRpc.swift` / `MikanAPITypes.swift` | The editor client: a websocket `NWConnection` speaking JSON-RPC 2.0 as `Mikan-1`, the envelope as pure logic, and the `Codable` wire types the app uses |
| `AlignmentMonitor.swift` | Follows the editor's alignment of the stream through the client, for stream mode's prompt |
| `ReturnFeedReceiver.swift` / `RtpH264Depacketizer.swift` / `H264StreamDecoder.swift` / `ReturnFeedView.swift` | The return feed: a UDP listener asking the editor for the composite through the client, RFC 6184 depacketizing (single NAL, FU-A, STAP-A), AVCC samples on an `AVSampleBufferDisplayLayer`, and the view that hosts the layer |
| `StreamingSession.swift` | Orchestrates capture → encode → packetize → send; the photo and movie primitives the flows record with; publishes status + stats |
| `CaptureArchive.swift` | The capture archive: the ustar writer and reader for the accepted subset, and the `capture.json` manifest |
| `CaptureFlow.swift` / `CaptureFlowSession.swift` | The step machine of each guided capture, and the session that drives it: working directory, shots, motion watch, packing |
| `DepthObservation.swift` / `FusionVolume.swift` / `MarchingCubesTables.swift` | MikanXR's occlusion mesh fusion ported to a sparse block volume: one frame's depth with the editor's flying pixel cull and confidence weights, the truncated signed distance integration, and marching cubes with tables generated from the editor's. `tools/fusion_replay` fuses a recorded take with it on a Mac and measures the mesh against the editor's build of the same take |
| `FusionWorker.swift` / `FusionOverlay.swift` / `FusionReplay.swift` | The live mesh: the queue that fuses a take's depth and extracts the changed regions, the SceneKit nodes that draw them, and the on-device replay of a stored capture |
| `CameraMotionDetector.swift` | Pose-against-reference motion test for the still kinds |
| `MovieRecorder.swift` / `PhotoCapture.swift` | AVAssetWriter H.264 recording and JPEG stills, each with a pose track |
| `PoseTrack.swift` / `DepthTrack.swift` / `CaptureStore.swift` | The pose track and depth record formats, take naming, and listing the archives in Documents |
| `LegacyCapturePacker.swift` | Packs the loose takes of an earlier build into archives at launch |
| `CaptureUploader.swift` / `CapturesView.swift` | Sequential HTTP upload of captures to MikanXR, and the Captures sheet that drives it |
| `CapturePreviewView.swift` / `ArchiveMemberResourceLoader.swift` | The full-screen capture preview, and the resource loader that plays a movie member from inside its archive |
| `CapturePromptViews.swift` | The flow and alignment prompts over the video |
| `CaptureSounds.swift` | Shutter and record start/stop system sounds |
| `SettingsView.swift` / `AppSettings.swift` | Configuration UI + persistence |
| `StatsOverlayView.swift` | Live telemetry overlay |

---

## Testing

Unit tests live in the `MikanARStreamerTests` target (H.264 encode, RTP packetization including pose-in-extension framing, the capture archive round trip, the capture flows and the motion detector, the pose track and depth records, movie recording, legacy take packing, the capture listing and upload addressing, the alignment poll, the depth fusion against MikanXR's own fusion test cases, and its regions). They run on the Simulator — no device required.

```bash
xcodebuild test \
  -project MikanARStreamer.xcodeproj \
  -scheme MikanARStreamer \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  CODE_SIGNING_ALLOWED=NO
```

To spot-check the Python receiver's decoders independently, run it against loopback while the app (or a synthetic sender) streams to `127.0.0.1`.

---

## License & Contributing

### License

Released under the **MIT License**. See [`LICENSE`](LICENSE) for the full text.

### Contributing

Contributions are welcome. The project is organized into work tracks documented in [`project_plan.md`](project_plan.md) (Track A = iPhone app, Tracks B–F = the Mikan/C++ receiving side).

1. Fork the repo and create a feature branch (`git checkout -b feature/my-change`).
2. Keep changes focused; match the existing code style and comment density.
3. Add or update tests for any protocol- or codec-affecting change, and ensure `xcodebuild test` passes.
4. Open a pull request describing the change and how you verified it.
