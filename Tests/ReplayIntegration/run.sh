#!/bin/zsh
# Standalone integration harness for Instant Replay storage and playback:
# ReplayCapture/ReplayStore -> ReplayVault -> ReplayCatalog -> ReplayReader/ReplayMatcher.
#
#   Tests/ReplayIntegration/run.sh
#
# Compiles the production sources as they are on disk (no mocks) with the app's concurrency
# settings. Every vault uses an ephemeral in-memory key and a temporary root, so the user's
# Keychain and caches stay untouched.
set -euo pipefail
here=${0:A:h}
repo=${here:h:h}
src=$repo/Prism/Sources/Replay
out=${TMPDIR:-/tmp}/replay-integration
mkdir -p "$out"
swiftc -O -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -module-name ReplayIntegration \
  "$src/ReplayCatalog.swift" "$src/ReplayStore.swift" "$src/ReplayMatcher.swift" \
  "$src/ReplayVault.swift" "$src/ReplayReader.swift" \
  "$here/main.swift" \
  -o "$out/replay-integration"
exec "$out/replay-integration" "$@"
