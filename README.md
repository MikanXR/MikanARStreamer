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
| Target FPS | `settings.fps` | `30` | 15 / 30 / 60 |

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

### Streaming from the app

1. Launch the app on a LiDAR device.
2. Open **Settings** → enter the Mikan host IP and base port.
3. Choose bitrate / FPS as needed.
4. Tap **Connect**. The status indicator transitions **grey → yellow → green** (disconnected → connecting → streaming); the telemetry panel appears while active.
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
| `StreamingSession.swift` | Orchestrates capture → encode → packetize → send; publishes status + stats |
| `SettingsView.swift` / `AppSettings.swift` | Configuration UI + persistence |
| `StatsOverlayView.swift` | Live telemetry overlay |

---

## Testing

Unit tests live in the `MikanARStreamerTests` target (H.264 encode, RTP packetization including pose-in-extension framing). They run on the Simulator — no device required.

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
