#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/modules" "$out/fixture"
export PRISM_REPLAY_CONTROL_FIXTURE="$out/fixture"
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors \
  -DPRISM_REPLAY -DPRISM_LOCAL_ENCLAVE -DPRISM_SERVICE_REPLAY \
  -module-cache-path "$out/modules" \
  Prism/Sources/Replay/Replay{Control,Pass,Catalog,Vault}.swift \
  Tests/ReplayControl/{Shims,main}.swift -o "$out/test"
"$out/test" exercise
"$out/test" reopen
"$out/test" verifyRestore
