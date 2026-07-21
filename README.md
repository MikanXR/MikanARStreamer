# MikanARStreamer

> MikanXR iPhone companion app — streams H.264 video, RVL-compressed LiDAR depth, and frame-exact camera pose to [MikanXR](https://github.com/MikanXR) over UDP.

<!-- Badge placeholders — replace with live CI/release badges -->
![Platform](https://img.shields.io/badge/platform-iOS%2016%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6.0-orange)
![Build](https://img.shields.io/badge/build-passing-brightgreen)
![License](https://img.shields.io/badge/license-MIT-green)

MikanARStreamer turns a LiDAR-equipped iPhone into a real-time capture source for MikanXR mixed-reality compositing. Each captured AR frame is fanned out over three synchronized UDP streams — hardware-encoded H.264 color video, losslessly-compressed depth, and camera pose + intrinsics — all correlated by a shared `frameSeq` so the receiver can reassemble frame-exact bundles regardless of arrival order.

---

## Features

- **Hardware H.264 video** — ARKit color frames encoded via `VideoToolbox` (`VTCompressionSession`, real-time, no B-frames) and packetized as RFC 6184 RTP.
- **Lossless depth streaming** — 256×192 LiDAR `sceneDepth` compressed with **RVL** (Run-Length Variable-length) into fragmented UDP packets; optional per-pixel confidence plane (RLE).
- **Frame-exact pose** — camera-to-world transform + intrinsics serialized per frame, bypassing composite-time tracking sampling on the Mikan side.
- **Shared `frameSeq` correlation** — one monotonic sequence number ties video/depth/pose together for order-independent reassembly.
- **In-app configuration** — host, base port, bitrate preset, target FPS, depth/confidence toggles, persisted across launches.
- **Live telemetry overlay** — measured FPS, video bitrate, RVL compression ratio, dropped-frame and send-error counters (sampled at ~2 Hz).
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
| Base port | `settings.basePort` | `27015` | video = base, depth = base+1, pose = base+2 |
| Bitrate | `settings.bitrate` | `medium` | Low = 2 Mbps · Medium = 6 Mbps · High = 12 Mbps |
| Target FPS | `settings.fps` | `30` | 15 / 30 / 60 |
| Stream Depth | `settings.depthEnabled` | `true` | Requests ARKit `.sceneDepth` |
| Send Confidence Map | `settings.sendConfidence` | `true` | Ignored when depth is off |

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
3. Choose bitrate / FPS and toggle depth as needed.
4. Tap **Connect**. The status indicator transitions **grey → yellow → green** (disconnected → connecting → streaming); the telemetry panel appears while active.
5. Tap **Disconnect** to stop.

### Driving a session programmatically

```swift
let session = StreamingSession()

session.start(config: StreamingConfig(
    host: "192.168.1.100",
    basePort: 27015,
    bitrate: 6_000_000,   // bits/sec
    fps: 30,
    depthEnabled: true,
    sendConfidence: true
))

// `connectionStatus` and `stats` are @Published for SwiftUI bindings.
// ...
session.stop()
```

### Validating output with the test receiver

The wire protocol *is* the API. Point the receiver at the same base port the app is configured with:

```bash
# Count matched frameSeq across all three streams (video/depth/pose)
python3 tools/test_receiver.py --base-port 27015

# Live H.264 preview (requires ffplay on PATH)
python3 tools/test_receiver.py --base-port 27015 --play

# Dump reassembled Annex-B video to a file
python3 tools/test_receiver.py --base-port 27015 --save-video out.h264

# Per-frame depth decode detail (RVL ratio, valid pixels, range)
python3 tools/test_receiver.py --base-port 27015 --verbose-depth
```

Example output (once per second):

```
[t=  3.1s] video: 30 frm / 30 pkt (gaps=0, bad=0) | depth: 30 frm (incomplete-dropped=0, ratio=1.18x, bad=0) | pose: 30 frm (bad=0) | matched(v+d+p)=30 matched(v+p)=30
```

### Wire protocol reference

The iPhone **pushes** UDP to Mikan on three ports. A shared `frameSeq` (`uint32`, big-endian, monotonic) correlates all three.

| Stream | Port | Format |
|---|---|---|
| Video | `basePort + 0` | RTP / RFC 6184 H.264 (PT `96`, SSRC `MIK1`), custom header extension (profile `0x1000`) carrying `frameSeq(4B) \| captureTimestampUs(8B)` |
| Depth | `basePort + 1` | Fragmented custom packets (20-byte header, magic `0xAD01`, type `1`); reassembled payload = `[u32 rvlLen][RVL depth 256×192 mm][u32 confLen][RLE confidence]` |
| Pose | `basePort + 2` | Single **104-byte** datagram (magic `0xAD01`, type `2`): header + row-major 4×4 transform + `fx,fy,cx,cy` + image width/height, all big-endian |

> **Note:** the pose datagram is 104 bytes (the 16-byte header + 64 + 16 + 8), documented in `PosePacketFramer.swift`. Depth values are millimeters with `0` meaning invalid.

---

## Tech Stack & Dependencies

| Layer | Technology |
|---|---|
| Language | Swift 6 |
| UI | SwiftUI |
| Capture | ARKit (`ARWorldTrackingConfiguration`, `sceneDepth`) |
| Video encode | AVFoundation / VideoToolbox (`VTCompressionSession`) |
| Networking | Network.framework (`NWConnection`, UDP) |
| Compression | Custom RVL depth codec + RLE confidence (pure Swift, no third-party deps) |
| Dev tooling | Python 3 (stdlib), optional FFmpeg |

**No third-party Swift package or CocoaPods/Carthage dependencies** — the app builds entirely against the Apple SDKs.

### Key components

| File | Responsibility |
|---|---|
| `ARCaptureController.swift` | ARSession capture, FPS throttling, depth gating, camera authorization |
| `H264Encoder.swift` | VideoToolbox H.264 compression |
| `H264RTPPacketizer.swift` | AVCC → Annex-B, RFC 6184 RTP packetization (single-NAL + FU-A) |
| `RVLCodec.swift` | RVL depth encode/decode + confidence RLE |
| `DepthPacketFramer.swift` | Depth frame → fragmented UDP datagrams |
| `PosePacketFramer.swift` | Pose → 104-byte datagram |
| `UDPStreamer.swift` | UDP send with connection-state + error tracking |
| `StreamingSession.swift` | Orchestrates capture → encode → packetize → send; publishes status + stats |
| `SettingsView.swift` / `AppSettings.swift` | Configuration UI + persistence |
| `StatsOverlayView.swift` | Live telemetry overlay |

---

## Testing

Unit tests live in the `MikanARStreamerTests` target (RVL round-trip, depth/pose framing, H.264 encode, RTP packetization). They run on the Simulator — no device required.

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
