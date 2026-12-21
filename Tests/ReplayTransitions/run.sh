#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/modules"
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors -DPRISM_SERVICE_REPLAY \
  -module-cache-path "$out/modules" \
  Prism/Sources/Replay/Replay{Vault,Catalog,Matcher,Store,Reader,Pass,Pipeline}.swift \
  Tests/ReplayDevice/{Fixture,TestShims}.swift Tests/ReplayTransitions/main.swift -o "$out/test"
"$out/test"
