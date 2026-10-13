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

### Build-time configuration

The only "environment" input for a build is the code-signing team, overridable at the command line:

```bash
# Override the signing team without editing project files
xcodebuild ... DEVELOPMENT_TEAM=YOUR_TEAM_ID

# Skip signing entirely (e.g. CI build/test on Simulator)
xcodebuild ... CODE_SIGNING_ALLOWED=NO
```

Bundle identifier: `com.mikan.ARStreamer`.

---

## Usage Instructions

### Capture modes

The capture screen has three modes, picked with the icon trio in the control bar. Streaming and recording are exclusive consumers of the camera frames, so starting one stops the other, and the mode is locked while either runs.

| Mode | Primary button | Produces |
|---|---|---|
| Stream | Connect / Disconnect | RTP video with pose to the Mikan host (below) |
| Video | Record / Stop | `Documents/take_YYYYMMDD_HHMMSS.mp4` (H.264 at the configured bitrate and FPS) plus `take_YYYYMMDD_HHMMSS.pose.json`, and on a LiDAR device the `.depth.bin` and `.conf.bin` depth sidecars |
| Photo | Shutter | `Documents/take_YYYYMMDD_HHMMSS.jpg` (sensor orientation, no EXIF rotation) plus its one-frame `.pose.json` |

The **marker reference** toggle (the viewfinder icon, shown in the two recording modes) arms the next capture as the marker reference for the most recent take: the same shot with MikanXR's origin ArUco marker in frame, named `<take>_marker.*`. It disarms after one capture. Capture the reference in the same app run as the take it belongs to: both pose tracks carry the same `session_id`, which is how the editor knows the solved alignment applies. Recordings finish before the app backgrounds, so a take is never truncated.

A capture is audible as well as visible: the shutter click for a photo, and the start and stop tones for a recording.

A video take also records the LiDAR. For the span of the take the ARKit session runs with `.sceneDepth` (the raw per-frame depth, not the smoothed variant) and autofocus off so the recorded intrinsics hold still, and each written movie frame's 256x192 depth and confidence maps go to two binary sidecars (below). The LiDAR is handed back when the take finishes; streaming and the marker reference take never use it. A device without LiDAR records video and pose only.

#### Captures panel

The photo-stack button in the control bar opens **Captures**, a list of everything on the phone. Each row shows a thumbnail, the take name, when it was shot, its size, a movie's length, a **Marker** badge for a marker reference, a pose-track icon when a sidecar sits beside the file, and a cube icon when the depth sidecars do. Swipe a row to upload or delete it, or tap **Edit** to select several and use **Upload Selected** or **Delete Selected**. Deleting a capture removes its sidecars too.

Upload POSTs each file to MikanXR's HTTP server at `/assets/upload`, one file at a time: movies land in the project's `movies` folder, photos in `textures`, and each sidecar follows its media. A row's progress is weighted by file size, since a take's depth sidecars can outweigh its movie. Set the destination with the **MikanXR HTTP Port** setting (`8090` by default) and the existing host field, and turn on **Allow connections from other machines** in the editor's HTTP Triggers panel, otherwise the server only answers the loopback address.

As a fallback the files are visible in the Files app and Finder (file sharing is enabled), and `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.mikan.ARStreamer --source Documents/<name>` pulls one from a script.

Once a take, its pose track, and the marker reference pair are in a MikanXR project's `movies` folder, point a File Video Source at them; the editor's Align Camera flow then samples the reference recording.

#### Pose track sidecar

Every movie and photo gets a `<name>.pose.json` beside it, the same fields the RTP extension carries:

```json
{"format": "mikan-pose-track", "version": 2, "session_id": "<UUID per ARKit world origin>",
 "image_width": 1920, "image_height": 1440, "first_capture_timestamp_us": 123456789,
 "depth_width": 256, "depth_height": 192, "depth_unit_mm": 1,
 "frames": [{"time_us": 0, "capture_timestamp_us": 123456789,
             "transform": [16 floats, row-major camera-to-world, raw ARKit world space],
             "fx": 1450.1, "fy": 1450.1, "cx": 960.0, "cy": 720.0}]}
```

`time_us` is relative to the first written frame and matches the movie's presentation times; a pose is only recorded for frames that reached the file. MikanXR's `docs/reference/videosources.md` is the authoritative description of how the editor consumes it.

#### Depth sidecars

A video take on a LiDAR device also gets `<name>.depth.bin` and `<name>.conf.bin`. Both are headerless arrays of fixed-size records, one per movie frame, in the same order as the pose track's `frames`, so record `i` is the depth of frame `i` and pose `i`. A depth record is `depth_width * depth_height` little-endian uint16 values in `depth_unit_mm` millimetres (0 where the sensor reported nothing), a confidence record the same count of uint8 values with ARKit's 0 low / 1 medium / 2 high. The three `depth_*` keys appear in the pose track only when the sidecars exist. The depth camera's intrinsics are the frame's colour intrinsics scaled by `depth_width / image_width` and `depth_height / image_height`. A frame that reached the movie before the sensor delivered is a zero record, so the files never fall out of step with the pose track.

### Streaming from the app

1. Launch the app.
2. Open **Settings** → enter the Mikan host IP and base port.
3. Choose bitrate / FPS as needed.
4. In Stream mode, tap **Connect**. The status indicator transitions **grey → yellow → green** (disconnected → connecting → streaming); the telemetry panel appears while active.
5. Tap **Disconnect** to stop.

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

While MikanXR's ARKit debug channel is listening, `arkit send <command>` reaches the running app and the reply comes back as plain `name value` lines:

| Command | Effect |
|---|---|
| `ping` | Replies `pong` |
| `verbose [on\|off]` | Toggles the per-frame encode trace relay |
| `stats` | Session counters, one per line, including `depthFramesWritten` for the recording in progress |
| `mode [photo\|video\|stream]` | Reads or sets the capture mode |
| `capture [marker]` | Takes a photo and replies with its paths, size and dimensions |
| `record [start [marker]\|stop]` | Starts or finishes a recording; `record` and `record start` reply with `depth on\|off`, and `record stop` adds the depth sidecar paths and frame counts when depth was recorded |
| `captures list` | One line per capture: `<name> <photo\|movie> <bytes> <sidecar\|-> <marker\|-> <depth\|->`, or `none` |
| `captures upload <name>` | Queues that capture for upload and replies `queued <name>`; the outcome is logged to the editor |
| `captures delete <name>` | Deletes the capture and its sidecars |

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
| Networking | Network.framework (`NWConnection`, UDP) |
| Dev tooling | Python 3 (stdlib), optional FFmpeg |

**No third-party Swift package or CocoaPods/Carthage dependencies** — the app builds entirely against the Apple SDKs.

### Key components

| File | Responsibility |
|---|---|
| `ARCaptureController.swift` | ARSession capture, FPS throttling, camera authorization |
| `H264Encoder.swift` | VideoToolbox H.264 compression |
| `H264RTPPacketizer.swift` | AVCC → Annex-B, RFC 6184 RTP packetization (single-NAL + FU-A); embeds pose in each packet's RTP header extension |
| `UDPStreamer.swift` | UDP send with connection-state + error tracking |
| `StreamingSession.swift` | Orchestrates capture → encode → packetize → send; owns the recording and photo modes; publishes status + stats |
| `MovieRecorder.swift` / `PhotoCapture.swift` | AVAssetWriter H.264 recording and JPEG stills, each with a pose track |
| `PoseTrack.swift` / `DepthTrack.swift` / `CaptureStore.swift` | The pose track and depth sidecar formats, take naming, and listing what is in Documents |
| `CaptureUploader.swift` / `CapturesView.swift` | Sequential HTTP upload of captures to MikanXR, and the Captures sheet that drives it |
| `CaptureSounds.swift` | Shutter and record start/stop system sounds |
| `SettingsView.swift` / `AppSettings.swift` | Configuration UI + persistence |
| `StatsOverlayView.swift` | Live telemetry overlay |

---

## Testing

Unit tests live in the `MikanARStreamerTests` target (H.264 encode, RTP packetization including pose-in-extension framing, the pose track and depth sidecars, movie recording, take naming). They run on the Simulator — no device required.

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
