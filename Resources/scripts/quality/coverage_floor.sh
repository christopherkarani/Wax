#!/usr/bin/env bash
# Fails when the tests run fewer lines of a source folder than the floor allows.
# Usage: coverage_floor.sh <codecov json> <source folder, e.g. Sources/WaxCore> <minimum percent>
# The JSON is the file `swift test --show-codecov-path` names after a --enable-code-coverage run.
set -euo pipefail

[[ $# -eq 3 ]] || { echo "Usage: $0 <codecov.json> <source folder> <minimum percent>" >&2; exit 64; }

python3 - "$@" <<'PY'
import json, sys

report, folder, floor = sys.argv[1], "/" + sys.argv[2].strip("/") + "/", float(sys.argv[3])
with open(report) as handle:
    files = json.load(handle)["data"][0]["files"]
lines = [(f["summary"]["lines"], f["filename"]) for f in files if folder in f["filename"]]
total = sum(summary["count"] for summary, _ in lines)
if total == 0:
    sys.exit(f"FAIL: no covered files under {folder} in {report}")
percent = 100 * sum(summary["covered"] for summary, _ in lines) / total
print(f"COVERAGE: {folder.strip('/')} {percent:.1f}% of {total} lines (floor {floor:g}%)")
if percent < floor:
    for summary, name in sorted(lines, key=lambda l: l[0]["covered"] - l[0]["count"])[:10]:
        print(f"  {summary['count'] - summary['covered']} lines not run in {name.split(folder)[-1]}")
    sys.exit("FAIL: coverage is below the floor. Test what you added; don't lower the floor.")
PY
