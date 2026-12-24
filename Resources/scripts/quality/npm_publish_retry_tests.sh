#!/usr/bin/env bash
set -euo pipefail

# retry-npm-publish.sh against a stub npm: no network, no real publish.

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRIPT="$ROOT_DIR/Resources/scripts/retry-npm-publish.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wax-npm-retry.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$WORK/bin" "$WORK/pkg"
echo '{"name": "waxmcp", "version": "9.9.9"}' > "$WORK/pkg/package.json"
# `npm publish` fails with the messages listed in $WORK/failures, one per attempt, then succeeds.
# `npm view` finds the version once $WORK/published or $WORK/already exists.
cat > "$WORK/bin/npm" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == view ]]; then [[ -f "$WORK/published" || -f "$WORK/already" ]] && echo 9.9.9; exit 0; fi
echo "$*" >> "$WORK/attempts"
message="$(sed -n "$(wc -l < "$WORK/attempts" | tr -d ' ')p" "$WORK/failures")"
[[ -z "$message" ]] && exit 0
[[ "$message" == *"but published"* ]] && touch "$WORK/published"
echo "npm error $message" >&2
exit 1
STUB
chmod +x "$WORK/bin/npm"

# run <expected exit status> <expected attempts> <failure per attempt...>
run() {
  local want_status="$1" want_attempts="$2" status=0; shift 2
  rm -f "$WORK/published"
  : > "$WORK/attempts"
  printf '%s\n' "$@" > "$WORK/failures"
  (cd "$WORK/pkg" && WORK="$WORK" PATH="$WORK/bin:$PATH" NPM_RETRY_DELAY=0 \
    bash "$SCRIPT" npm publish --access public --provenance) > "$WORK/out" 2>&1 || status=$?
  [[ "$status" == "$want_status" ]] || fail "'$*': exit $status, expected $want_status: $(cat "$WORK/out")"
  local attempts; attempts="$(wc -l < "$WORK/attempts" | tr -d ' ')"
  [[ "$attempts" == "$want_attempts" ]] || fail "'$*': $attempts attempts, expected $want_attempts"
}

run 0 1 ""
grep -Fxq 'publish --access public --provenance' "$WORK/attempts" || fail "arguments must reach npm unchanged"
run 0 2 "code TLOG_CREATE_ENTRY_ERROR"
run 0 3 "code TLOG_CREATE_ENTRY_ERROR" "code E503"
run 1 3 "code TLOG_CREATE_ENTRY_ERROR" "code ECONNRESET" "code E500" "code E500"
# The registry took the package but the answer got lost.
run 0 1 "code E504 but published"
# It took the package, and `npm view` showed that only after the next attempt.
run 0 2 "code E504" "code E403 You cannot publish over the previously published versions"
# This version was on npm before: that package may differ from this one.
touch "$WORK/already"
run 1 0 "code E504"
grep -Fq 'already on npm' "$WORK/out" || fail "a taken version must be named as the cause: $(cat "$WORK/out")"
! grep -Fq 'NPM_TOKEN' "$WORK/out" || fail "a taken version is not a token problem: $(cat "$WORK/out")"
rm "$WORK/already"
# A bad token stays bad.
run 1 1 "code E404" "code E404"
grep -Fq 'NPM_TOKEN' "$WORK/out" || fail "a refused publish must name the token: $(cat "$WORK/out")"
run 1 1 "code E401"
run 1 1 "code E403"

echo "npm_publish_retry_tests: ok"
