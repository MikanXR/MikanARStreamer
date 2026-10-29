#!/bin/sh
# Builds fusion_replay for macOS from the app's fusion sources, into $TMPDIR
set -e
here="$(cd "$(dirname "$0")" && pwd)"
sources="$here/../../MikanARStreamer"
swiftc -O -swift-version 6 "$sources/DepthObservation.swift" "$sources/FusionVolume.swift"     "$sources/MarchingCubesTables.swift" "$sources/FusionWorker.swift" "$here/main.swift" -o "${TMPDIR:-/tmp}/fusion_replay"
echo "${TMPDIR:-/tmp}/fusion_replay"
