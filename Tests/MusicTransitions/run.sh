#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library -swift-version 6 -warnings-as-errors -default-isolation MainActor -strict-concurrency=complete \
  -module-cache-path "$PWD/.build/replay-modules" Prism/Sources/Engine/NowPlaying.swift \
  Prism/Sources/Replay/ReplayPass.swift Tests/MusicTransitions/main.swift -o "$out/check"
"$out/check"
