#!/usr/bin/env python3
"""
UDP stream listener for testing MikanARStreamer's video output.

Binds to a single UDP port (basePort) and prints received datagrams with
timing and size information. Run this on your Mac and point the app at
127.0.0.1 with the same basePort. Pose now rides inside the video RTP
stream's own per-packet header extension rather than a separate basePort+2
channel — see tools/test_receiver.py for a receiver that actually decodes
the RTP/pose wire format; this script only does raw per-port packet counting.

Usage:
    python3 test_udp_listener.py              # listens on 5004
    python3 test_udp_listener.py --port 6000  # listens on 6000
    python3 test_udp_listener.py --duration 10  # auto-exit after 10 seconds
"""

import argparse
import socket
import struct
import threading
import time
import sys

MAGIC = 0xAD01
TYPE_NAMES = {0: "UNKNOWN", 2: "POSE", 3: "VIDEO"}

# Per-port counters (protected by a lock).
_lock = threading.Lock()
_stats = {}  # port -> {packets: int, bytes: int, first: float, last: float}


def parse_header(data, port_label):
    """Parse the first 12 bytes of a Mikan wire packet header."""
    if len(data) < 12:
        return None
    magic, version, ptype = struct.unpack("!HBB", data[:4])
    if magic != MAGIC:
        return None
    frame_seq = struct.unpack("!I", data[4:8])[0]
    return {
        "version": version,
        "type": ptype,
        "typeName": TYPE_NAMES.get(ptype, f"TYPE_{ptype}"),
        "frameSeq": frame_seq,
    }


def listener(port, label, duration):
    """Listen for UDP datagrams on *port* and print summary lines."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(1.0)
    sock.bind(("0.0.0.0", port))

    start_time = time.monotonic()
    print(f"[{label}] Listening on :{port} ...")

    try:
        while True:
            elapsed = time.monotonic() - start_time
            if duration and elapsed >= duration:
                break

            try:
                data, addr = sock.recvfrom(65535)
            except socket.timeout:
                continue

            now = time.monotonic()
            with _lock:
                if port not in _stats:
                    _stats[port] = {
                        "packets": 0,
                        "bytes": 0,
                        "first": now,
                        "last": now,
                    }
                s = _stats[port]
                s["packets"] += 1
                s["bytes"] += len(data)
                s["last"] = now

            hdr = parse_header(data, label)
            if hdr:
                type_label = hdr["typeName"]
                seq = hdr["frameSeq"]
                print(
                    f"[{label}] {type_label:8s} seq={seq:<10} "
                    f"size={len(data):>5}b  from {addr[0]}:{addr[1]}"
                )
            else:
                print(
                    f"[{label}] UNKNOWN  size={len(data):>5}b  "
                    f"from {addr[0]}:{addr[1]}"
                )
    finally:
        sock.close()
        print(f"[{label}] Stopped.")


def print_summary():
    """Print a final summary of all ports."""
    print("\n" + "=" * 60)
    print("STREAM SUMMARY")
    print("=" * 60)
    with _lock:
        for port in sorted(_stats):
            s = _stats[port]
            label = {
                "video": "VIDEO",
            }.get(port, f"PORT_{port}")
            duration = s["last"] - s["first"] if s["packets"] > 1 else 0
            bps = s["bytes"] / duration * 8 if duration > 0 else 0
            pps = s["packets"] / duration if duration > 0 else 0
            print(
                f"  {label:8s} (:{port})  "
                f"{s['packets']:>6} pkts  "
                f"{s['bytes']:>10} bytes  "
                f"{bps:>10.0f} bps  "
                f"{pps:>8.1f} pps  "
                f"{duration:>6.2f}s"
            )
    print("=" * 60)


def main():
    parser = argparse.ArgumentParser(description="MikanARStreamer UDP test listener")
    parser.add_argument(
        "--port", type=int, default=5004,
        help="Base UDP port (default: 5004)."
    )
    parser.add_argument(
        "--duration", type=float, default=0,
        help="Auto-exit after N seconds (0 = run until Ctrl-C)."
    )
    args = parser.parse_args()

    base = args.port
    duration = args.duration if args.duration > 0 else None

    ports = [
        (base, "video"),
    ]

    threads = []
    for port, label in ports:
        t = threading.Thread(target=listener, args=(port, label, duration), daemon=True)
        t.start()
        threads.append(t)

    # Wait for Ctrl-C or duration.
    try:
        if duration:
            time.sleep(duration + 1)
        else:
            print("\nPress Ctrl-C to stop and print summary.\n")
            while True:
                time.sleep(1)
    except KeyboardInterrupt:
        pass

    print_summary()


if __name__ == "__main__":
    main()
