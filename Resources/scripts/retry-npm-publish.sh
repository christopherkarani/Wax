#!/usr/bin/env bash
set -euo pipefail

# Runs an npm publish command, trying again when npm or the provenance log had a
# passing problem. Run it in the package's directory:
#   retry-npm-publish.sh npm publish --access public --provenance

ATTEMPTS=3
DELAY="${NPM_RETRY_DELAY:-30}"
LOG="$(mktemp "${TMPDIR:-/tmp}/npm-publish.XXXXXX")"
trap 'rm -f "$LOG"' EXIT

NAME="$(node -p 'require("./package.json").name')"
VERSION="$(node -p 'require("./package.json").version')"

published() { [[ "$(npm view "$NAME@$VERSION" version 2>/dev/null || true)" == "$VERSION" ]]; }

if published; then
  echo "::error::$NAME@$VERSION is already on npm, and a version can't be replaced. Release a new version." >&2
  exit 1
fi

for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
  if "$@" 2>&1 | tee "$LOG"; then exit 0; fi

  # npm may have taken the package although the answer was an error. `npm view` can show that
  # late, and then the next attempt is told that the version exists.
  if published || { ((attempt > 1)) && grep -q 'previously published' "$LOG"; }; then
    echo "$NAME@$VERSION is on npm; ignoring the error above."
    exit 0
  fi

  if grep -Eq 'E401|E403|E404|ENEEDAUTH' "$LOG"; then
    # npm answers 404, not 403, when the token may not publish the package.
    echo "::error::npm refused to publish $NAME@$VERSION. The NPM_TOKEN secret has expired or may not publish $NAME." >&2
    exit 1
  fi
  grep -Eq 'TLOG_|E429|E5[0-9][0-9]|ECONNRESET|ECONNREFUSED|ETIMEDOUT|EAI_AGAIN|ENOTFOUND|socket hang up' "$LOG" || exit 1

  if ((attempt < ATTEMPTS)); then
    echo "Attempt $attempt of $ATTEMPTS failed on npm's side; trying again in $((DELAY * attempt)) seconds."
    sleep "$((DELAY * attempt))"
  fi
done
echo "::error::npm publish failed $ATTEMPTS times. Nothing is wrong with the package: re-run this job later." >&2
exit 1
