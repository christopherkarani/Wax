#!/usr/bin/env bash
set -euo pipefail

# Points the Swift install snippets at the newest published version. SwiftPM and
# Xcode read plain `<version>` tags, which release-waxmcp.yml pushes after the
# gates pass, so a version that is only being prepared cannot be installed yet.
#
#   update-swift-install-version.sh            use the newest tag on GitHub
#   update-swift-install-version.sh --print    list the versions in the snippets

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
XCODE_PROJECT="Resources/skills/public/wax/references/xcode-project.md"
SNIPPETS=(
  README.md
  Resources/locales/README.{es,fr,ja,ko,pt,zh-CN}.md
  Sources/Wax/Wax.docc/Articles/GettingStarted.md
  Resources/website/docs/ios/getting-started.md
  Resources/skills/public/wax/SKILL.md
)

cd "$ROOT"
if [[ "${1:-}" == "--print" ]]; then
  for doc in "${SNIPPETS[@]}"; do
    sed -nE 's|.*christopherkarani/Wax\.git", from: "([^"]+)".*|\1|p' "$doc" | sed "s|\$| $doc|"
  done
  sed -nE 's|.*minimumVersion = ([0-9.]+);.*|\1|p' "$XCODE_PROJECT" | sed "s|\$| $XCODE_PROJECT|"
  exit 0
fi

VERSION="$(git ls-remote --tags https://github.com/christopherkarani/Wax.git \
  | sed -nE 's|.*refs/tags/([0-9]+\.[0-9]+\.[0-9]+)$|\1|p' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
[[ -n "$VERSION" ]] || { echo "error: found no published version" >&2; exit 1; }
export VERSION
perl -pi -e 's|(christopherkarani/Wax\.git", from: ")[^"]+"|$1$ENV{VERSION}"|' "${SNIPPETS[@]}"
perl -pi -e 's|(minimumVersion = )[0-9.]+;|$1$ENV{VERSION};|' "$XCODE_PROJECT"
echo "$VERSION"
