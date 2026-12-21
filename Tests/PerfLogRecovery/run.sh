#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# Isolate the real writer from LiveEngine and MLX. Add a test-only queue barrier.
{
  echo 'import Darwin
import Foundation
import Synchronization
final class PerfRecorder {'
  sed -n '/^    private nonisolated struct Session:/,/^    }$/p
          /^    private nonisolated final class LogWriter:/,/^    }$/p
          /^    private nonisolated static func pruneOldLogs(/,/^    }$/p' Prism/Sources/Engine/PerfRecorder.swift |
    sed '/final class LogWriter:/a\
        func flush() { queue.sync {} }
    '
  echo '}'
  cat Tests/PerfLogRecovery/main.swift
} > "$out/main.swift"
swiftc -swift-version 6 -default-isolation MainActor -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$PWD/.build/replay-modules" "$out/main.swift" -o "$out/test"
"$out/test" "$out"
