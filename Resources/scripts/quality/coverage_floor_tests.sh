#!/usr/bin/env bash
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/coverage_floor.sh"
WORKFLOW="$(cd "$(dirname "$0")/../../.." && pwd)/.github/workflows/waxcore-linux.yml"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# 80 of 100 lines run in Sources/A; Sources/AB must not count towards it.
cat >"$TMP_DIR/report.json" <<'JSON'
{"data": [{"files": [
  {"filename": "/repo/Sources/A/one.swift", "summary": {"lines": {"count": 60, "covered": 60}}},
  {"filename": "/repo/Sources/A/two.swift", "summary": {"lines": {"count": 40, "covered": 20}}},
  {"filename": "/repo/Sources/AB/other.swift", "summary": {"lines": {"count": 900, "covered": 0}}}
]}]}
JSON

output="$(bash "$SCRIPT" "$TMP_DIR/report.json" Sources/A 80)" || fail "80% must meet a floor of 80%"
[[ "$output" == "COVERAGE: Sources/A 80.0% of 100 lines (floor 80%)" ]] || fail "unexpected output: $output"

if output="$(bash "$SCRIPT" "$TMP_DIR/report.json" Sources/A 81 2>&1)"; then
  fail "80% must not meet a floor of 81%"
fi
[[ "$output" == *"20 lines not run in two.swift"* ]] || fail "must name the least covered file: $output"

if bash "$SCRIPT" "$TMP_DIR/report.json" Sources/Missing 0 >/dev/null 2>&1; then
  fail "a folder with no files must fail, not pass as empty"
fi

grep -Fq 'Resources/scripts/quality/coverage_floor.sh' "$WORKFLOW" \
  || fail "Linux CI must check the WaxCore coverage floor"

echo "coverage_floor_tests: ok"
