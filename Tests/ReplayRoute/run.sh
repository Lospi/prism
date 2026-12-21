#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors \
  -module-cache-path "$PWD/.build/replay-modules" Prism/Sources/Audio/RingBuffer.swift \
  Prism/Sources/Engine/StreamResampler.swift Prism/Sources/Replay/ReplayMatcher.swift \
  Tests/ReplayRoute/main.swift -o "$out/check"
"$out/check" "${1:-.build/corpus}"
