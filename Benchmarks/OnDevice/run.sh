#!/bin/sh
# One size of the benchmark: ./run.sh RUN SIZE WAX LONGMEMEVAL [ULTRACHAT]
# Goes on where it was if it is started again. Keep the Mac plugged in and its lid open.
set -eu
run=$1 size=$2 wax=$3 longmemeval=$4 ultrachat=${5:-}
here=$(cd "$(dirname "$0")" && pwd)
bench=$here/app/build/OnDeviceBench.app/Contents/MacOS/ondevice-bench
memory() { python3 "$here/memory.py" "$@" --out "$run"; }
missing() { [ ! -e "$run/memory-$1.jsonl" ]; }

[ -e "$run/questions.jsonl" ] ||
    memory store --size "$size" --longmemeval "$longmemeval" ${ultrachat:+--ultrachat "$ultrachat"}
for s in recent text-search perfect; do
    if missing $s; then memory find --system $s; fi
done
# Spotlight has room for one run at a time here.
"$bench" index --run "$run"
"$bench" wait --run "$run"
for s in spotlight-search sentence-embeddings; do
    if missing $s; then
        "$bench" find --run "$run" --system $s
        memory take --system $s --found "$run/found-$s.jsonl"
    fi
done
if missing wax-1; then
    "$(swift build -c release --package-path "$here/.." --show-bin-path)/wax-ondevice-find" "$run"
    memory take --system wax-1 --found "$run/found-wax-1.jsonl"
fi
if missing wax-2; then memory find --system wax-2 --wax "$wax"; fi

"$bench" answer --run "$run" --system none
for s in spotlight-tool spotlight-tool-2 spotlight-tool-3; do "$bench" answer --run "$run" --system $s; done
for s in perfect wax-2 wax-1 spotlight-search text-search sentence-embeddings recent; do
    for budget in 1000 300; do "$bench" answer --run "$run" --system $s --budget $budget; done
done
"$bench" clean
