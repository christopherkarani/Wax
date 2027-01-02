#!/bin/sh
# One step of the benchmark for one size: ./run.sh STEP RUN SIZE WAX LONGMEMEVAL [ULTRACHAT]
#   index      the messages, and Spotlight's index in an app of its own for this size
#   others     what every other system finds, and the answers, while Spotlight still reads for the meaning
#   spotlight  waits for that, at most 24 hours, then Apple's two searches and their answers
#   times      40 of the questions again with every system, for the time that an answer takes
# Each step goes on where it was if it is started again. Keep the Mac plugged in and its lid open.
set -eu
step=$1 run=$2 size=$3 wax=$4 longmemeval=$5 ultrachat=${6:-}
here=$(cd "$(dirname "$0")" && pwd)
bench=$here/app/build/$size/OnDeviceBench.app/Contents/MacOS/ondevice-bench
memory() { python3 "$here/memory.py" "$@" --out "$run"; }
missing() { [ ! -e "$run/memory-$1.jsonl" ]; }
answers() { # RUN SYSTEM ...: with both budgets
    in=$1
    shift
    for s in "$@"; do
        for budget in 1000 300; do "$bench" answer --run "$in" --system "$s" --budget $budget; done
    done
}

case $step in
index)
    [ -e "$run/questions.jsonl" ] ||
        memory store --size "$size" --longmemeval "$longmemeval" ${ultrachat:+--ultrachat "$ultrachat"}
    [ -e "$run/indexed" ] && exit 0
    "$here/app/build.sh" "$size"
    "$bench" index --run "$run"
    "$bench" wait --run "$run"
    touch "$run/indexed"
    ;;
others)
    for s in recent text-search perfect; do
        if missing $s; then memory find --system $s; fi
    done
    if missing sentence-embeddings; then
        "$bench" find --run "$run" --system sentence-embeddings
        memory take --system sentence-embeddings --found "$run/found-sentence-embeddings.jsonl"
    fi
    if missing wax-1; then
        "$(swift build -c release --package-path "$here/.." --show-bin-path)/wax-ondevice-find" "$run"
        memory take --system wax-1 --found "$run/found-wax-1.jsonl"
    fi
    if missing wax-2; then memory find --system wax-2 --wax "$wax"; fi
    "$bench" answer --run "$run" --system none
    answers "$run" perfect wax-2 wax-1 text-search sentence-embeddings recent
    ;;
spotlight)
    [ -e "$run/ready.json" ] || python3 "$here/spotlight.py" "$run" "$bench"
    if missing spotlight-search; then
        "$bench" find --run "$run" --system spotlight-search
        memory take --system spotlight-search --found "$run/found-spotlight-search.jsonl"
    fi
    for s in spotlight-tool spotlight-tool-2 spotlight-tool-3; do "$bench" answer --run "$run" --system $s; done
    answers "$run" spotlight-search
    ;;
times)
    mkdir -p "$run/times"
    awk 'NR % 5 == 1' "$run/questions.jsonl" > "$run/times/questions.jsonl"
    for file in "$run"/memory-*.jsonl "$run/messages.jsonl" "$run/passages.jsonl"; do
        ln -sf "../$(basename "$file")" "$run/times/"
    done
    "$bench" answer --run "$run/times" --system none
    "$bench" answer --run "$run/times" --system spotlight-tool
    answers "$run/times" perfect wax-2 wax-1 spotlight-search text-search sentence-embeddings recent
    ;;
*)
    echo "no step $step" >&2
    exit 1
    ;;
esac
