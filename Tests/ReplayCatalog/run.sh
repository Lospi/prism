#!/bin/sh
# Builds ReplayCatalog with the test vault under the app's isolation settings and runs the harness.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${TMPDIR:-/tmp}/ReplayCatalogTests.$$
trap 'rm -f "$out"' EXIT
swiftc -swift-version 6 -default-isolation MainActor -strict-concurrency=complete -warnings-as-errors \
    -o "$out" \
    "$repo/Prism/Sources/Replay/ReplayCatalog.swift" \
    "$here/TestReplayVault.swift" \
    "$here/main.swift"
"$out"
