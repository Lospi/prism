#!/bin/zsh
# Builds ReplayMatcher.swift with the app's isolation settings (Swift 6, default MainActor, complete strict
# concurrency, warnings as errors) together with the standalone harness, then runs it.
# Usage: Tests/ReplayMatcher/run.sh [--quick] [--debug]
# The matcher is snapshotted first, so edits made while the suite runs cannot break the build, and the
# report names the exact version measured.
set -euo pipefail
here=${0:A:h}
root=${here:h:h}
work=$(mktemp -d "${TMPDIR:-/tmp}/replay-matcher.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp "$root/Prism/Sources/Replay/ReplayMatcher.swift" "$work/ReplayMatcher.swift"
echo "ReplayMatcher.swift sha256 $(shasum -a 256 "$work/ReplayMatcher.swift" | cut -c1-16)"
swiftc -O -swift-version 6 -default-isolation MainActor -strict-concurrency=complete -warnings-as-errors \
    "$root/Prism/Sources/Engine/StreamResampler.swift" "$root/Prism/Sources/Audio/RingBuffer.swift" \
    "$work/ReplayMatcher.swift" "$here/Synth.swift" "$here/main.swift" -o "$work/replay-matcher-tests"
"$work/replay-matcher-tests" "$@"
