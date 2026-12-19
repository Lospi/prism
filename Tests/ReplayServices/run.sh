#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors \
  -module-cache-path "$PWD/.build/replay-modules" \
  Prism/Sources/Replay/Replay{Vault,Catalog,Matcher,Store,Reader,Pipeline}.swift \
  Tests/ReplayDevice/{Fixture,TestShims}.swift Tests/ReplayServices/main.swift -o "$out/test"
"$out/test"
