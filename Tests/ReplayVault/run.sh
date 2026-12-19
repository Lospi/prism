#!/bin/zsh
# Standalone tests and benchmarks for Prism/Sources/Replay/ReplayVault.swift.
#
#   Tests/ReplayVault/run.sh                 # correctness tests
#   Tests/ReplayVault/run.sh --bench [file]  # codec, size, seek and write benchmarks
#
# Builds with the app's concurrency settings: Swift 6, MainActor default isolation, approachable
# concurrency. Every vault uses an ephemeral in-memory key, so the user's Keychain stays untouched.
set -euo pipefail
here=${0:A:h}
repo=${here:h:h}
out=${TMPDIR:-/tmp}/replayvault-tests
mkdir -p "$out"
swiftc -O -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -warnings-as-errors \
  -module-name ReplayVaultTests \
  "$repo/Prism/Sources/Replay/ReplayVault.swift" \
  "$here/Support.swift" "$here/Tests.swift" "$here/Bench.swift" "$here/main.swift" \
  -o "$out/replayvault"
exec "$out/replayvault" "$@"
