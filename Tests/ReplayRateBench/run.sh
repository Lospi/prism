#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
swiftc -O -swift-version 6 -warnings-as-errors -default-isolation MainActor \
  -module-cache-path "$dir/modules" Prism/Sources/Audio/RingBuffer.swift \
  Prism/Sources/Engine/StreamResampler.swift Tests/ReplayRateBench/main.swift -o "$dir/bench"
"$dir/bench"
