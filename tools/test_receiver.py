#!/usr/bin/env python3
"""Local UDP test receiver for the Mikan AR Streamer iPhone app (Ticket A14).

A throwaway dev tool — NOT shipped, not part of the Xcode project. It validates
the iPhone's video output independently of Mikan. Requires only the Python 3
standard library; `ffplay` (from FFmpeg) is optional and only needed for the
live video preview.

It binds a single UDP socket:

    video -> basePort + 0   (RTP / RFC 6184 H.264)

Pose rides inside that same RTP stream's own per-packet header extension (RFC
5285 two-byte-header form) rather than arriving on a separate channel — there
is no longer a `basePort + 2` pose socket. This prints, roughly once per
second, video frame/packet progress plus (if verbose) the decoded pose
attached to each frame. Wire format mirrors the Swift sender exactly (see
H264RTPPacketizer.swift's `makeExtensionPayload`).

Usage:
    python3 tools/test_receiver.py --base-port 27015
    python3 tools/test_receiver.py --base-port 27015 --play          # live preview via ffplay
    python3 tools/test_receiver.py --base-port 27015 --save-video out.h264
"""

import argparse
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time

# RFC 5285 two-byte-header extension profile ("defined by profile" value).
TWO_BYTE_EXT_PROFILE = 0x1000
ARKIT_EXT_ELEMENT_ID = 1
POSE_PAYLOAD_SIZE = 100  # frameSeq(4) | timestampUs(8) | transform[16](64) | fx,fy,cx,cy(16) | w,h(8)


# ---------------------------------------------------------------------------
# Per-stream statistics
# ---------------------------------------------------------------------------

class StreamStats:
    def __init__(self, name):
        self.name = name
        self.packets = 0
        self.bytes = 0
        self.frames = set()      # distinct frameSeq values seen
        self.pose_frames = set()  # distinct frameSeq values that carried a pose payload
        self.last_seq = None
        self.gaps = 0             # count of skipped frameSeq values
        self.bad = 0               # malformed packets

    def note_frame(self, seq, has_pose):
        self.frames.add(seq)
        if has_pose:
            self.pose_frames.add(seq)
        if self.last_seq is not None:
            # Wrap-safe forward delta (frameSeq is UInt32, monotonically increasing).
            delta = (seq - self.last_seq) & 0xFFFFFFFF
            if 1 < delta < 0x80000000:
                self.gaps += delta - 1
        if self.last_seq is None or ((seq - self.last_seq) & 0xFFFFFFFF) < 0x80000000:
            self.last_seq = seq


# ---------------------------------------------------------------------------
# Video (RTP / RFC 6184) + pose-in-extension parsing + Annex-B reassembly
# ---------------------------------------------------------------------------

class VideoReceiver:
    def __init__(self, stats, verbose_pose=False, sink=None):
        self.stats = stats
        self.verbose_pose = verbose_pose
        self.sink = sink                 # callable(bytes) for completed Annex-B NALs, or None
        self._fu_buffer = None           # bytearray while assembling an FU-A NAL

    def handle(self, data):
        self.stats.packets += 1
        self.stats.bytes += len(data)
        if len(data) < 12:
            self.stats.bad += 1
            return
        b0 = data[0]
        version = b0 >> 6
        has_ext = (b0 >> 4) & 0x1
        cc = b0 & 0x0F
        if version != 2:
            self.stats.bad += 1
            return
        offset = 12 + cc * 4
        frame_seq = None
        has_pose = False
        if has_ext:
            if len(data) < offset + 4:
                self.stats.bad += 1
                return
            profile, ext_words = struct.unpack_from(">HH", data, offset)
            ext_start = offset + 4
            ext_len = ext_words * 4
            ext = data[ext_start:ext_start + ext_len]
            offset = ext_start + ext_len
            frame_seq, has_pose = self._parse_extension(profile, ext)
        payload = data[offset:]
        if frame_seq is not None:
            self.stats.note_frame(frame_seq, has_pose)
        if self.sink is not None and payload:
            self._reassemble(payload)

    def _parse_extension(self, profile, ext):
        """Returns (frame_seq, has_pose) from an RFC 5285 extension block, or (None, False)."""
        if profile == TWO_BYTE_EXT_PROFILE:
            # Two-byte-header form: 2-byte element ID/length header, then the
            # element payload. Mikan/the current sender only ever emits one
            # element (id=arkitRTPHeaderExtensionId, len=100, the pose-bearing
            # payload) - see H264RTPPacketizer.makeExtensionPayload.
            if len(ext) < 2:
                return None, False
            element_id = ext[0]
            element_len = ext[1]
            if element_id != ARKIT_EXT_ELEMENT_ID or element_len != POSE_PAYLOAD_SIZE:
                return None, False
            payload = ext[2:2 + POSE_PAYLOAD_SIZE]
            if len(payload) < POSE_PAYLOAD_SIZE:
                return None, False
            return self._parse_pose_payload(payload)
        elif profile == 0xBEDE:
            # Legacy one-byte-header form (frameSeq + timestamp only, no pose) -
            # kept only for interop with an older build of the sender.
            if len(ext) < 4:
                return None, False
            frame_seq = struct.unpack_from(">I", ext, 0)[0]
            return frame_seq, False
        return None, False

    def _parse_pose_payload(self, payload):
        """Decode the 100-byte ARKitPoseInRTPPayload and print it if verbose."""
        frame_seq, ts = struct.unpack_from(">IQ", payload, 0)
        floats = struct.unpack_from(">22f", payload, 12)
        transform = floats[0:16]   # row-major 4x4
        fx, fy, cx, cy = floats[16:20]
        img_w, img_h = floats[20:22]
        if self.verbose_pose:
            tx, ty, tz = transform[3], transform[7], transform[11]
            print(f"    pose  seq={frame_seq} pos=({tx:+.3f},{ty:+.3f},{tz:+.3f}) "
                  f"fx={fx:.1f} fy={fy:.1f} cx={cx:.1f} cy={cy:.1f} res={img_w:.0f}x{img_h:.0f}")
        return frame_seq, True

    def _reassemble(self, payload):
        """Turn one RTP payload into Annex-B NAL bytes fed to the sink."""
        nal_type = payload[0] & 0x1F
        if 1 <= nal_type <= 23:
            # Single-NAL-unit mode.
            self._flush_fu()
            self.sink(b"\x00\x00\x00\x01" + payload)
        elif nal_type == 28:
            # FU-A fragmentation (RFC 6184 §5.8).
            if len(payload) < 2:
                return
            fu_indicator = payload[0]
            fu_header = payload[1]
            start = fu_header & 0x80
            end = fu_header & 0x40
            frag_nal_type = fu_header & 0x1F
            frag = payload[2:]
            if start:
                nal_header = (fu_indicator & 0xE0) | frag_nal_type
                self._fu_buffer = bytearray(b"\x00\x00\x00\x01")
                self._fu_buffer.append(nal_header)
                self._fu_buffer.extend(frag)
            elif self._fu_buffer is not None:
                self._fu_buffer.extend(frag)
            if end and self._fu_buffer is not None:
                self.sink(bytes(self._fu_buffer))
                self._fu_buffer = None
        # Other modes (STAP-A, etc.) aren't produced by this encoder — ignore.

    def _flush_fu(self):
        self._fu_buffer = None


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def make_socket(bind_host, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
    except OSError:
        pass
    sock.bind((bind_host, port))
    sock.setblocking(False)
    return sock


def main():
    parser = argparse.ArgumentParser(description="Mikan AR Streamer UDP test receiver")
    parser.add_argument("--base-port", type=int, default=27015,
                        help="video RTP port (pose rides inside it; default 27015)")
    parser.add_argument("--bind", default="0.0.0.0",
                        help="bind address (default 0.0.0.0 — accepts remote senders)")
    parser.add_argument("--save-video", metavar="PATH",
                        help="write reassembled Annex-B H.264 to this file")
    parser.add_argument("--play", action="store_true",
                        help="pipe reassembled H.264 to ffplay for a live preview")
    parser.add_argument("--verbose-pose", action="store_true",
                        help="print per-frame pose detail")
    args = parser.parse_args()

    video_port = args.base_port

    # --- Optional video sink (file and/or ffplay) ---
    video_file = open(args.save_video, "wb") if args.save_video else None
    ffplay = None
    if args.play:
        exe = shutil.which("ffplay")
        if exe is None:
            print("[warn] --play requested but ffplay not found on PATH; skipping preview")
        else:
            ffplay = subprocess.Popen(
                [exe, "-loglevel", "warning", "-fflags", "nobuffer",
                 "-flags", "low_delay", "-f", "h264", "-i", "-"],
                stdin=subprocess.PIPE)

    def video_sink(nal_bytes):
        if video_file is not None:
            video_file.write(nal_bytes)
        if ffplay is not None and ffplay.stdin is not None:
            try:
                ffplay.stdin.write(nal_bytes)
            except (BrokenPipeError, OSError):
                pass

    sink = video_sink if (video_file or ffplay) else None

    video_stats = StreamStats("video")
    video = VideoReceiver(video_stats, verbose_pose=args.verbose_pose, sink=sink)

    socks = {
        make_socket(args.bind, video_port): video,
    }

    running = {"go": True}

    def on_sigint(_signum, _frame):
        running["go"] = False

    signal.signal(signal.SIGINT, on_sigint)

    print(f"Listening: video={video_port} (pose embedded in video RTP extension) "
          f"(bind {args.bind}). Ctrl-C to stop.")

    start = time.monotonic()
    last_report = start
    while running["go"]:
        readable, _, _ = select.select(list(socks.keys()), [], [], 0.2)
        for sock in readable:
            receiver = socks[sock]
            # Drain all queued datagrams from this socket.
            while True:
                try:
                    data, _addr = sock.recvfrom(65535)
                except BlockingIOError:
                    break
                except OSError:
                    break
                receiver.handle(data)

        now = time.monotonic()
        if now - last_report >= 1.0:
            print_report(now - start, video_stats)
            last_report = now

    print("\n--- Final summary ---")
    print_report(time.monotonic() - start, video_stats, final=True)

    for sock in socks:
        sock.close()
    if video_file is not None:
        video_file.close()
        print(f"Wrote Annex-B video to {args.save_video}")
    if ffplay is not None and ffplay.stdin is not None:
        try:
            ffplay.stdin.close()
        except OSError:
            pass


def print_report(elapsed, video_stats, final=False):
    header = "FINAL" if final else f"t={elapsed:5.1f}s"
    print(f"[{header}] "
          f"video: {len(video_stats.frames)} frm / {video_stats.packets} pkt "
          f"(gaps={video_stats.gaps}, bad={video_stats.bad}) | "
          f"pose: {len(video_stats.pose_frames)} frm")


if __name__ == "__main__":
    sys.exit(main())
