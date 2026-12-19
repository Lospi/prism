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
swiftc -O -swift-version 6 -default-isolation MainActor "$here:h:h/Prism/Sources/Replay/ReplayMatcher.swift" "$here/main.swift" -o "$root/test"
"$root/test" "$root"
