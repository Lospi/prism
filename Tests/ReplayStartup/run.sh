#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
# Use the real worker-to-mixer cursor handoff without loading MLX.
{
  echo 'import Synchronization'
  sed -n '/^nonisolated final class PlaybackBoundary:/,/^}/p' Prism/Sources/Engine/LiveEngine.swift
} > "$dir/PlaybackBoundary.swift"
swiftc -swift-version 6 -warnings-as-errors -default-isolation MainActor \
  -module-cache-path "$PWD/.build/replay-modules" Prism/Sources/Audio/RingBuffer.swift \
  Prism/Sources/Engine/StreamResampler.swift "$dir/PlaybackBoundary.swift" Tests/ReplayStartup/main.swift -o "$dir/check"
"$dir/check"
