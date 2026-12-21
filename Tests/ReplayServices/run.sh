#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/modules"
flags=(-O)
if [[ ${1:-} == --audit ]]; then flags+=(-DPRISM_REPLAY_AUDIT); fi
swiftc "${flags[@]}" -swift-version 6 -default-isolation MainActor -warnings-as-errors \
  -module-cache-path "$out/modules" \
  Prism/Sources/Audio/RingBuffer.swift Prism/Sources/Engine/StreamResampler.swift \
  Prism/Sources/Replay/Replay{Vault,Catalog,Matcher,Store,Reader,Pass,Pipeline}.swift \
  Tests/ReplayDevice/{Fixture,TestShims}.swift Tests/ReplayServices/main.swift -o "$out/test"
"$out/test"
