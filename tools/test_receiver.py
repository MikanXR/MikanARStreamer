#!/usr/bin/env python3
"""Local UDP test receiver for the Mikan AR Streamer iPhone app (Ticket A14).

A throwaway dev tool — NOT shipped, not part of the Xcode project. It validates
the full iPhone output (video / depth / pose) independently of Mikan, well before
Tracks C/D exist. Requires only the Python 3 standard library; `ffplay` (from
FFmpeg) is optional and only needed for the live video preview.

It binds three UDP sockets:

    video  -> basePort + 0   (RTP / RFC 6184 H.264)
    depth  -> basePort + 1   (fragmented custom packets, RVL + RLE)
    pose   -> basePort + 2   (single 104-byte datagram)

and prints, roughly once per second, matched `frameSeq` progress across all three
streams plus per-stream packet/byte counts, depth reassembly health, and RVL
compression ratios. Wire formats mirror the Swift senders exactly (see
DepthPacketFramer.swift, H264RTPPacketizer.swift, PosePacketFramer.swift).

Usage:
    python3 tools/test_receiver.py --base-port 27015
    python3 tools/test_receiver.py --base-port 27015 --play          # live preview via ffplay
    python3 tools/test_receiver.py --base-port 27015 --save-video out.h264
    python3 tools/test_receiver.py --base-port 27015 --verbose-depth  # per-frame RVL detail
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

DEPTH_MAGIC = 0xAD01
POSE_MAGIC = 0xAD01
TYPE_DEPTH = 1
TYPE_POSE = 2
DEPTH_W, DEPTH_H = 256, 192
DEPTH_PIXELS = DEPTH_W * DEPTH_H
POSE_PACKET_SIZE = 104  # NOTE: spec says 100; the real Swift layout is 104 (16-byte header).
STALE_SECONDS = 1.0     # drop incomplete depth frames older than this


# ---------------------------------------------------------------------------
# RVL decode (mirrors RVLCodec.swift)
# ---------------------------------------------------------------------------

def _unpack_nibbles(data):
    """High nibble first, then low nibble — matches packNibbles()."""
    nibbles = []
    for b in data:
        nibbles.append((b >> 4) & 0xF)
        nibbles.append(b & 0xF)
    return nibbles


def _decode_nibbles(nibbles, offset):
    """3 data bits per nibble, LSB first; high bit (0x8) = continuation."""
    result = 0
    shift = 0
    n = len(nibbles)
    while offset < n:
        nib = nibbles[offset]
        offset += 1
        result |= (nib & 0x7) << shift
        shift += 3
        if (nib & 0x8) == 0:
            break
    return result, offset


def _zigzag_decode(value):
    if value % 2 == 0:
        return value // 2
    return -(value // 2) - 1


def rvl_decode(data, expected_count=DEPTH_PIXELS):
    """Decode RVL bytes to a list of UInt16 depth values (mm). 0 = invalid."""
    if expected_count <= 0:
        return []
    nibbles = _unpack_nibbles(data)
    result = [0] * expected_count
    offset = 0
    pos = 0
    n = len(nibbles)
    while pos < expected_count and offset < n:
        zero_run, offset = _decode_nibbles(nibbles, offset)
        for _ in range(zero_run):
            if pos >= expected_count:
                break
            result[pos] = 0
            pos += 1
        if pos >= expected_count:
            break
        run_length, offset = _decode_nibbles(nibbles, offset)
        prev = 0
        for k in range(run_length):
            if pos >= expected_count:
                break
            enc, offset = _decode_nibbles(nibbles, offset)
            delta = _zigzag_decode(enc)
            value = delta if k == 0 else prev + delta
            prev = value
            result[pos] = value & 0xFFFF
            pos += 1
    return result


def unpack_confidence_rle(data):
    """[value, runLength] byte pairs -> expanded confidence list."""
    result = []
    i = 0
    while i + 1 < len(data):
        value = data[i]
        run = data[i + 1]
        result.extend([value] * run)
        i += 2
    return result


# ---------------------------------------------------------------------------
# Per-stream statistics
# ---------------------------------------------------------------------------

class StreamStats:
    def __init__(self, name):
        self.name = name
        self.packets = 0
        self.bytes = 0
        self.frames = set()      # distinct frameSeq values completed/seen
        self.last_seq = None
        self.gaps = 0            # count of skipped frameSeq values
        self.bad = 0             # malformed packets

    def note_frame(self, seq):
        self.frames.add(seq)
        if self.last_seq is not None:
            # Wrap-safe forward delta (frameSeq is UInt32, monotonically increasing).
            delta = (seq - self.last_seq) & 0xFFFFFFFF
            if 1 < delta < 0x80000000:
                self.gaps += delta - 1
        if self.last_seq is None or ((seq - self.last_seq) & 0xFFFFFFFF) < 0x80000000:
            self.last_seq = seq


# ---------------------------------------------------------------------------
# Video (RTP / RFC 6184) parsing + Annex-B reassembly
# ---------------------------------------------------------------------------

class VideoReceiver:
    def __init__(self, stats, sink=None):
        self.stats = stats
        self.sink = sink                 # callable(bytes) for completed Annex-B NALs, or None
        self._fu_buffer = None           # bytearray while assembling an FU-A NAL
        self.compression = None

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
        if has_ext:
            if len(data) < offset + 4:
                self.stats.bad += 1
                return
            _profile, ext_words = struct.unpack_from(">HH", data, offset)
            ext_start = offset + 4
            ext_len = ext_words * 4
            ext = data[ext_start:ext_start + ext_len]
            offset = ext_start + ext_len
            # Extension data payload: frameSeq(4B) | captureTimestampUs(8B), big-endian.
            if len(ext) >= 4:
                frame_seq = struct.unpack_from(">I", ext, 0)[0]
        payload = data[offset:]
        if frame_seq is not None:
            self.stats.note_frame(frame_seq)
        if self.sink is not None and payload:
            self._reassemble(payload)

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
# Depth fragment reassembly
# ---------------------------------------------------------------------------

class DepthAssembly:
    __slots__ = ("frag_count", "fragments", "first_seen", "timestamp")

    def __init__(self, frag_count, timestamp):
        self.frag_count = frag_count
        self.fragments = {}
        self.first_seen = time.monotonic()
        self.timestamp = timestamp


class DepthReceiver:
    def __init__(self, stats, verbose=False):
        self.stats = stats
        self.verbose = verbose
        self.pending = {}          # frameSeq -> DepthAssembly
        self.dropped_incomplete = 0
        self.last_ratio = 0.0

    def handle(self, data):
        self.stats.packets += 1
        self.stats.bytes += len(data)
        if len(data) < 20:
            self.stats.bad += 1
            return
        magic, version, ptype, frame_seq, ts, frag_index, frag_count = \
            struct.unpack_from(">HBBIQHH", data, 0)
        if magic != DEPTH_MAGIC or ptype != TYPE_DEPTH:
            self.stats.bad += 1
            return
        chunk = data[20:]

        asm = self.pending.get(frame_seq)
        if asm is None:
            asm = DepthAssembly(frag_count, ts)
            self.pending[frame_seq] = asm
        asm.fragments[frag_index] = chunk  # dict dedups duplicate fragments

        if len(asm.fragments) == asm.frag_count:
            del self.pending[frame_seq]
            self._complete(frame_seq, asm)

        self._sweep()

    def _complete(self, frame_seq, asm):
        payload = b"".join(asm.fragments[i] for i in range(asm.frag_count))
        try:
            rvl_len = struct.unpack_from(">I", payload, 0)[0]
            rvl_bytes = payload[4:4 + rvl_len]
            conf_off = 4 + rvl_len
            conf_len = struct.unpack_from(">I", payload, conf_off)[0]
            conf_bytes = payload[conf_off + 4:conf_off + 4 + conf_len]
        except struct.error:
            self.stats.bad += 1
            return
        if len(rvl_bytes) != rvl_len or len(conf_bytes) != conf_len:
            self.stats.bad += 1
            return

        depth = rvl_decode(rvl_bytes, DEPTH_PIXELS)
        conf = unpack_confidence_rle(conf_bytes)

        ok = len(depth) == DEPTH_PIXELS
        raw_bytes = DEPTH_PIXELS * 2
        self.last_ratio = (raw_bytes / rvl_len) if rvl_len else 0.0
        self.stats.note_frame(frame_seq)

        if self.verbose:
            valid = sum(1 for d in depth if d != 0)
            nonzero = [d for d in depth if d != 0]
            dmin = min(nonzero) if nonzero else 0
            dmax = max(nonzero) if nonzero else 0
            conf_ok = "ok" if len(conf) == DEPTH_PIXELS else f"conf={len(conf)}"
            print(f"    depth seq={frame_seq} frags={asm.frag_count} "
                  f"rvl={rvl_len}B ratio={self.last_ratio:.2f}x "
                  f"valid={valid}/{DEPTH_PIXELS} range={dmin}-{dmax}mm {conf_ok}"
                  + ("" if ok else "  !! decode length mismatch"))
        if not ok:
            self.stats.bad += 1

    def _sweep(self):
        now = time.monotonic()
        stale = [seq for seq, asm in self.pending.items()
                 if now - asm.first_seen > STALE_SECONDS]
        for seq in stale:
            del self.pending[seq]
            self.dropped_incomplete += 1


# ---------------------------------------------------------------------------
# Pose parsing
# ---------------------------------------------------------------------------

class PoseReceiver:
    def __init__(self, stats, verbose=False):
        self.stats = stats
        self.verbose = verbose
        self.last = None

    def handle(self, data):
        self.stats.packets += 1
        self.stats.bytes += len(data)
        if len(data) != POSE_PACKET_SIZE:
            self.stats.bad += 1
            return
        magic, version, ptype, frame_seq, ts = struct.unpack_from(">HBBIQ", data, 0)
        if magic != POSE_MAGIC or ptype != TYPE_POSE:
            self.stats.bad += 1
            return
        floats = struct.unpack_from(">22f", data, 16)
        transform = floats[0:16]   # row-major 4x4
        fx, fy, cx, cy = floats[16:20]
        img_w, img_h = floats[20:22]
        self.stats.note_frame(frame_seq)
        self.last = (frame_seq, fx, fy, cx, cy, img_w, img_h)
        if self.verbose:
            tx, ty, tz = transform[3], transform[7], transform[11]
            print(f"    pose  seq={frame_seq} pos=({tx:+.3f},{ty:+.3f},{tz:+.3f}) "
                  f"fx={fx:.1f} fy={fy:.1f} cx={cx:.1f} cy={cy:.1f} res={img_w:.0f}x{img_h:.0f}")


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def make_socket(bind_host, port):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    # Generous receive buffer — depth frames arrive as bursts of fragments.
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
                        help="video=base+0, depth=base+1, pose=base+2 (default 27015)")
    parser.add_argument("--bind", default="0.0.0.0",
                        help="bind address (default 0.0.0.0 — accepts remote senders)")
    parser.add_argument("--save-video", metavar="PATH",
                        help="write reassembled Annex-B H.264 to this file")
    parser.add_argument("--play", action="store_true",
                        help="pipe reassembled H.264 to ffplay for a live preview")
    parser.add_argument("--verbose-depth", action="store_true",
                        help="print per-frame depth decode detail")
    parser.add_argument("--verbose-pose", action="store_true",
                        help="print per-frame pose detail")
    args = parser.parse_args()

    video_port = args.base_port
    depth_port = args.base_port + 1
    pose_port = args.base_port + 2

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
    depth_stats = StreamStats("depth")
    pose_stats = StreamStats("pose")
    video = VideoReceiver(video_stats, sink=sink)
    depth = DepthReceiver(depth_stats, verbose=args.verbose_depth)
    pose = PoseReceiver(pose_stats, verbose=args.verbose_pose)

    socks = {
        make_socket(args.bind, video_port): video,
        make_socket(args.bind, depth_port): depth,
        make_socket(args.bind, pose_port): pose,
    }

    running = {"go": True}

    def on_sigint(_signum, _frame):
        running["go"] = False

    signal.signal(signal.SIGINT, on_sigint)

    print(f"Listening: video={video_port} depth={depth_port} pose={pose_port} "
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
            print_report(now - start, video_stats, depth_stats, pose_stats, depth)
            last_report = now

    print("\n--- Final summary ---")
    print_report(time.monotonic() - start, video_stats, depth_stats, pose_stats, depth, final=True)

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


def print_report(elapsed, video_stats, depth_stats, pose_stats, depth, final=False):
    common = video_stats.frames & depth_stats.frames & pose_stats.frames
    v_and_p = video_stats.frames & pose_stats.frames
    header = "FINAL" if final else f"t={elapsed:5.1f}s"
    print(f"[{header}] "
          f"video: {len(video_stats.frames)} frm / {video_stats.packets} pkt "
          f"(gaps={video_stats.gaps}, bad={video_stats.bad}) | "
          f"depth: {len(depth_stats.frames)} frm "
          f"(incomplete-dropped={depth.dropped_incomplete}, ratio={depth.last_ratio:.2f}x, "
          f"bad={depth_stats.bad}) | "
          f"pose: {len(pose_stats.frames)} frm (bad={pose_stats.bad}) | "
          f"matched(v+d+p)={len(common)} matched(v+p)={len(v_and_p)}")


if __name__ == "__main__":
    sys.exit(main())
