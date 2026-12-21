#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -warnings-as-errors -default-isolation MainActor -strict-concurrency=complete \
  -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances \
  -module-cache-path "$PWD/.build/replay-modules" Prism/Sources/Engine/LiveBuffer{Profiles,Policy}.swift \
  Tests/LiveBufferPolicy/main.swift -o "$dir/check"
"$dir/check" "$@"
