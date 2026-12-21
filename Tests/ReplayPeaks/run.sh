#!/bin/zsh
# Measure stereo sample peaks using Prism's production sample-rate converter.
set -euo pipefail
here=${0:A:h}
src=${here:h:h}/Prism/Sources
out=$(mktemp -d "${TMPDIR:-/tmp}/prism-replay-peaks.XXXXXX")
trap 'rm -rf "$out"' EXIT

swiftc -O -swift-version 6 -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -module-cache-path "$out/module-cache" \
  "$src/Engine/StreamResampler.swift" "$src/Audio/RingBuffer.swift" \
  "$here/main.swift" -o "$out/replay-peaks"
"$out/replay-peaks"
