#!/usr/bin/env bash
set -euo pipefail

# The Swift install snippets must name a version people can install: a plain
# `<version>` tag that exists on GitHub. `from:` picks up newer ones by itself.

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
UPDATE="$ROOT_DIR/Resources/scripts/update-swift-install-version.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }

versions="$(bash "$UPDATE" --print)" || fail "cannot read the install snippets"
[[ "$(wc -l <<< "$versions" | tr -d ' ')" -ge 10 ]] || fail "install snippets went missing: $versions"
unique="$(cut -d' ' -f1 <<< "$versions" | sort -u)"
[[ "$(wc -l <<< "$unique" | tr -d ' ')" == 1 ]] || fail "install snippets disagree: $versions"

tags="$(git ls-remote --tags https://github.com/christopherkarani/Wax.git)" || fail "cannot list the published tags"
grep -Eq "refs/tags/${unique//./\\.}\$" <<< "$tags" \
  || fail "the install snippets say $unique, which was never tagged; run Resources/scripts/update-swift-install-version.sh"

# Preparing a release must not point people at a version that isn't out yet.
if grep -Fq 'Wax\.git", from:' "$ROOT_DIR/Resources/scripts/sync-waxmcp-version.sh"; then
  fail "sync-waxmcp-version.sh must leave the Swift install snippets alone"
fi

echo "swift_install_snippets_tests: ok ($unique)"
