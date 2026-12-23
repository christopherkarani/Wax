#!/usr/bin/env bash
# Runs one WaxLockCheck check on a connected, unlocked iPhone and judges its log.
#
#   run.sh <device> <bundle id> locked
#   run.sh <device> <bundle id> suspend automatic|whileOpen [cycles] [--busy]
#
# Install the app first (see README.md). Raw logs are kept in results/.
set -euo pipefail

cd "$(dirname "$0")"
device=$1 bundle=$2 check=$3
shift 3
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p results

launch() { xcrun devicectl device process launch --device "$device" "$@"; }

fetch_log() {
    xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
        --domain-identifier "$bundle" --source Documents/log.jsonl --destination "$1"
}

# Names of this app's crash logs on the phone. Other apps' logs are never read or copied.
crash_log_names() {
    local listing
    listing=$(mktemp)
    xcrun devicectl device info files --device "$device" --domain-type systemCrashLogs \
        --json-output "$listing" >/dev/null
    { grep -oE '[^"]*WaxLockCheck[^"/]*\.ips' "$listing" || true; } | tr -d '\\' | sort -u
    rm -f "$listing"
}

# Each check starts from an empty log, so it judges only its own run.
xcrun devicectl device uninstall app --device "$device" "$bundle" >/dev/null 2>&1 || true
xcrun devicectl device install app --device "$device" "${WAX_LOCK_CHECK_APP:?path to the built WaxLockCheck.app}"

case "$check" in
locked)
    log="results/$stamp-locked.jsonl"
    launch --terminate-existing "$bundle" --locked
    echo "Lock the iPhone with the side button now. Leave it locked for 4 minutes, then unlock it."
    sleep "${WAX_LOCK_SECONDS:-300}"
    fetch_log "$log"
    python3 check_log.py locked "$log"
    ;;
suspend)
    locking=$1 cycles=${2:-20} busy=${3:-}
    log="results/$stamp-suspend-$locking${busy:+-busy}.jsonl"
    crashes="results/$stamp-suspend-$locking${busy:+-busy}-crashes"
    mkdir -p "$crashes"
    crash_log_names >"$crashes/before.txt"
    launch --terminate-existing "$bundle" --suspend "$locking" ${busy:+"$busy"}
    sleep 20
    for ((cycle = 1; cycle <= cycles; cycle++)); do
        echo "cycle $cycle of $cycles"
        # Opening Settings puts the app in the background. iOS suspends it within about 30 seconds.
        launch com.apple.Preferences >/dev/null || { echo "launch failed; is the phone locked?" >&2; break; }
        sleep 50
        # Without --terminate-existing this resumes the app, or starts it again if iOS ended it.
        launch "$bundle" --suspend "$locking" ${busy:+"$busy"} >/dev/null \
            || { echo "launch failed; is the phone locked?" >&2; break; }
        sleep 5
    done
    fetch_log "$log"
    # Only the crash logs that this run added.
    crash_log_names >"$crashes/after.txt"
    comm -13 "$crashes/before.txt" "$crashes/after.txt" | while IFS= read -r name; do
        xcrun devicectl device copy from --device "$device" --domain-type systemCrashLogs \
            --source "$name" --destination "$crashes/$(basename "$name")" </dev/null \
            || echo "could not copy $name" >&2
    done
    if [[ "$locking" == whileOpen ]]; then
        python3 check_log.py suspend "$log" --cycles "$cycles" --crash-logs "$crashes" --control
    else
        python3 check_log.py suspend "$log" --cycles "$cycles" --crash-logs "$crashes"
    fi
    ;;
*)
    echo "unknown check: $check" >&2
    exit 2
    ;;
esac
