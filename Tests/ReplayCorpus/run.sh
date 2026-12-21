#!/bin/zsh
set -euo pipefail
here=${0:A:h}
root=${1:-.build/corpus}
mkdir -p "$root"
for file in "$root"/*.mp3; do
    if [[ ! -s "$file.pcm" || ! -s "$file.pcm.48" ]]; then
        ffmpeg -nostdin -loglevel error -y -i "$file" -ac 1 -ar 44100 -f f32le "$file.pcm" -af 'aresample=48000,aresample=44100' -ac 1 -f f32le "$file.pcm.48"
    fi
done
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/modules"
repo=${here:h:h}
swiftc -O -swift-version 6 -default-isolation MainActor -warnings-as-errors \
  -module-cache-path "$out/modules" \
  "$repo"/Prism/Sources/Replay/Replay{Matcher,Vault,Catalog,Store,Reader,Pass,Pipeline}.swift \
  "$repo/Tests/ReplayDevice/TestShims.swift" "$here/main.swift" -o "$out/test"
"$out/test" "$root"
