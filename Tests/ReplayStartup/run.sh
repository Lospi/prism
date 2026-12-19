#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -warnings-as-errors -default-isolation MainActor \
  -module-cache-path "$PWD/.build/replay-modules" Prism/Sources/Audio/RingBuffer.swift \
  Prism/Sources/Engine/StreamResampler.swift Tests/ReplayStartup/main.swift -o "$dir/check"
"$dir/check"
