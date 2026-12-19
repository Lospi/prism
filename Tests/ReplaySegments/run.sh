#!/bin/zsh
# Standalone integration suite for Prism/Sources/Replay/ReplaySegments.swift:
# ReplaySegmentStore -> ReplayVault (real encrypted files) -> ReplayMatcher.
#
#   Tests/ReplaySegments/run.sh
#
# Compiles the production sources with the app's Swift 6 concurrency settings and
# warnings-as-errors. Uses ephemeral in-memory keys and temporary roots only.
set -euo pipefail
here=${0:A:h}
repo=${here:h:h}
src=$repo/Prism/Sources/Replay
out=${TMPDIR:-/tmp}/replay-segments-tests
mkdir -p "$out"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$out/module-cache}"
swiftc -O -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -warnings-as-errors \
  -module-name ReplaySegmentsTests \
  "$src/ReplayVault.swift" \
  "$src/ReplayMatcher.swift" \
  "$src/ReplaySegments.swift" \
  "$here/main.swift" \
  -o "$out/replay-segments"
exec "$out/replay-segments" "$@"
