#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
for opts in "" "-DPRISM_REPLAY_AUDIT"; do
    swiftc -O -swift-version 6 -warnings-as-errors -strict-concurrency=complete -default-isolation MainActor \
        -module-cache-path "$PWD/.build/replay-modules" $opts \
        Prism/Sources/Replay/ReplayMatcher.swift Tests/ReplayMatcher/Synth.swift \
        Tests/ReplayBandAudit/main.swift -o "$out/check"
    "$out/check"
done
