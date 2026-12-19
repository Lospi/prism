#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
export CLANG_MODULE_CACHE_PATH="$PWD/.build/replay-modules"
# Compile the actual instrument order without linking MLX or loading model weights.
sed -n '/^public struct BSRoformerConfig:/,/^}/p' Packages/StemSeparation/Sources/StemSeparation/BSRoformer.swift > "$out/Config.swift"
swiftc -swift-version 6 -emit-module -emit-object -parse-as-library -module-name StemSeparation \
  -emit-module-path "$out/StemSeparation.swiftmodule" "$out/Config.swift" -o "$out/Config.o"
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors -DPRISM_SERVICE_REPLAY \
  -I "$out" "$out/Config.o" Prism/Sources/Replay/Replay{Vault,Catalog,Matcher,Store,Reader,Pipeline,ServiceWork}.swift \
  Tests/ReplayDevice/{Fixture,TestShims}.swift Tests/ReplayTransitions/{Shims,main}.swift -o "$out/test"
"$out/test"
