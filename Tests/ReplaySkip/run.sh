#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Exercise the worker's actual closures without starting HAL or loading MLX.
engine=Prism/Sources/Engine/LiveEngine.swift
separator=Packages/StemSeparation/Sources/StemSeparation/StreamingSeparator.swift
{
  echo 'import Accelerate
import Foundation
import os
import CryptoKit
import Synchronization
public enum ChunkSeparator { public struct Timing: Sendable {} }'
  sed -n '/^public protocol StreamingChunkModel:/,/^}/p; /^public struct StreamingPlan:/,/^}/p; /^public final class StreamingSeparator:/,/^}/p' "$separator"
  while IFS= read -r line; do
    if [[ "$line" == '// WORKER' ]]; then
      sed -n '/^        func enterLive(/,/^        }$/p; /^        func finishTail(/,/^        }$/p; /^        func resetReplay(/,/^        }$/p; /^        func finishBeforeSkip(/,/^        }$/p' "$engine"
    elif [[ "$line" == '// OPENING' ]]; then
      sed -n '/^        func recoverOpening(/,/^        }$/p; /^        func checkOpening(/,/^        }$/p' "$engine"
    else
      printf '%s\n' "$line"
    fi
  done < Tests/ReplaySkip/main.swift
} > "$out/main.swift"
swiftc -DPRISM_REPLAY_AUDIT -swift-version 6 -default-isolation MainActor -warnings-as-errors -module-cache-path "$PWD/.build/replay-modules" \
  Prism/Sources/Engine/LiveBuffer{Profiles,Policy}.swift Prism/Sources/Audio/RingBuffer.swift Prism/Sources/Engine/StreamResampler.swift \
  Prism/Sources/Replay/Replay{Vault,Catalog,Matcher,Store,Reader,Pass,Pipeline}.swift \
  Tests/ReplayDevice/{Fixture,TestShims}.swift "$out/main.swift" -o "$out/check"
"$out/check"
