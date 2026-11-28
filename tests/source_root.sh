#!/usr/bin/env bash
# The source_root input against reports carrying different client values:
# runs prepare.sh on a fixture report, and find-pr.sh for the input check.
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../scripts" && pwd)"
failures=0

fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

# Prints the uploaded `.meta.source_root`, or `<missing>`, for a report whose
# meta is `$1`, with the source_root input `$2`.
stamped() {
  local work
  work=$(mktemp -d)
  mkdir "$work/artifact"
  printf '{"type":"hotpath_report","meta":%s}' "$1" > "$work/artifact/report.json"
  echo '{"number":7,"base":{"sha":"b","ref":"main"},"head":{"sha":"h","ref":"f"}}' > "$work/pr.json"
  WORK_DIR="$work" REPORT_FILE=report.json SOURCE_ROOT="$2" bash "$scripts/prepare.sh" > /dev/null
  jq -r '.meta | if has("source_root") then .source_root else "<missing>" end' "$work/upload.json"
  rm -rf "$work"
}

expect() {
  local meta=$1 input=$2 want=$3 got
  got=$(stamped "$meta" "$input")
  [ "$got" = "$want" ] || fail "meta $meta, input '$input': got '$got', want '$want'"
}

# Automatic: a valid client value is kept, an invalid or missing one removed.
expect '{"source_root":"crates/bench"}' "" "crates/bench"
expect '{"source_root":""}' "" ""
expect '{}' "" "<missing>"
for invalid in '"../x"' '"/abs"' '"C:/x"' '"a\\\\b"' '"a\u0001b"' '1' 'null'; do
  expect "{\"source_root\":$invalid}" "" "<missing>"
done
long=$(printf 'a%.0s' $(seq 1025))
expect "{\"source_root\":\"$long\"}" "" "<missing>"

# Explicit: `.` forces the repository root, a directory overrides the client.
expect '{"source_root":"crates/bench"}' "." ""
expect '{"source_root":"crates/bench"}' "bench" "bench"
expect '{}' "bench" "bench"

# An invalid explicit input fails the input check before anything else.
for invalid in "../x" "/abs" "C:/x" 'a\b' "$long"; do
  if output=$(BENCHMARK=b ARTIFACT_NAME=a REPORT_FILE=report.json SOURCE_ROOT="$invalid" \
    GITHUB_EVENT_NAME=workflow_run bash "$scripts/find-pr.sh" 2>&1); then
    fail "input '$invalid' was accepted"
  elif [[ "$output" != *"the source_root input must"* ]]; then
    fail "input '$invalid': $output"
  fi
done

if [ "$failures" -gt 0 ]; then
  exit 1
fi
echo "source_root: all cases passed"
