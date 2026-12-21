#!/bin/zsh
# Standalone physical macOS audio output verification harness for Instant Replay.
#
#   Tests/ReplayDevice/run.sh                # build and run on default physical output device (silent)
#   Tests/ReplayDevice/run.sh --build-only   # compile only
#
# Compiles the production Replay, Audio, RingBuffer, and StreamResampler sources unmodified with
# the app's concurrency settings. Uses an ephemeral in-memory key and temporary storage, writes
# strictly zero bytes to hardware audio buffers (silent output), never opens a microphone, and
# never alters system audio settings or touches user apps.
set -euo pipefail
here=${0:A:h}
repo=${here:h:h}
replay=$repo/Prism/Sources/Replay
audio=$repo/Prism/Sources/Audio
engine=$repo/Prism/Sources/Engine
out=${TMPDIR:-/tmp}/replay-device
modcache=$(mktemp -d)
trap 'rm -rf "$modcache"' EXIT
mkdir -p "$out"

swiftc -O -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -warnings-as-errors \
  -module-cache-path "$modcache" \
  -module-name ReplayDevice \
  "$audio/CoreAudio+Helpers.swift" \
  "$audio/RingBuffer.swift" \
  "$engine/StreamResampler.swift" \
  "$replay/ReplayCatalog.swift" \
  "$replay/ReplayStore.swift" \
  "$replay/ReplayMatcher.swift" \
  "$replay/ReplayVault.swift" \
  "$replay/ReplayReader.swift" \
  "$replay/ReplayPass.swift" \
  "$replay/ReplayPipeline.swift" \
  "$here/Fixture.swift" "$here/TestShims.swift" \
  "$here/PhysicalOutputDevice.swift" \
  "$here/ReplayDeviceEngine.swift" \
  "$here/main.swift" \
  -o "$out/replay-device"

if [[ "${1:-}" == "--build-only" ]]; then
  echo "Built $out/replay-device"
  exit 0
fi

exec "$out/replay-device" "$@"
