#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -O -swift-version 6 -warnings-as-errors -default-isolation MainActor -D PRISM_LOCAL_ENCLAVE \
  Prism/Sources/Replay/Replay{Vault,Enclave}.swift Tests/ReplayEnclave/main.swift -o "$work/test"
codesign --force --sign - "$work/test"
service="dev.lospi.Prism.Probe.$(uuidgen)"
trap '"$work/test" "$service" "$work" cleanup; rm -rf "$work"' EXIT
"$work/test" "$service" "$work" create
"$work/test" "$service" "$work" reopen
