#!/bin/bash
set -euo pipefail
app=${1:?Supply the executable}
file=${2:?Supply an authorized local recording}
shift 2
id=$(uuidgen)
run_probe() { "$app" --replay-local-test "$file" --enclave-probe "$id" "$@"; }
cleanup() {
  local result=$?
  trap - EXIT
  run_probe cleanup || { echo 'Probe cleanup failed' >&2; exit 1; }
  exit "$result"
}
trap cleanup EXIT
first=$(run_probe create "$@") || { printf '%s\n' "$first" >&2; exit 1; }
second=$(run_probe reopen "$@") || { printf '%s\n' "$second" >&2; exit 1; }
printf '%s\n%s\n' "$first" "$second"
test "$(grep '^Rendered ' <<<"$first")" = "$(grep '^Rendered ' <<<"$second")"
grep -q '^Rendered ' <<<"$first"
