#!/usr/bin/env bash
set -euo pipefail

# validate-congruency.sh — Assert all Wax deployment channels share the same version
# Usage: scripts/validate-congruency.sh [--json] [--quiet]
#   --json:  machine-parseable JSON output
#   --quiet: suppress output on success (only print on failure)
#
# Exit codes:
#   0 = all version surfaces are congruent
#   1 = version mismatch detected

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── Configuration ───────────────────────────────────────────────────────────
NPM_PKG="$ROOT/Resources/npm/waxmcp"
SERVER_SWIFT="$ROOT/Sources/Wax/WaxReleaseInfo.swift"
CLI_SWIFT="$ROOT/Sources/WaxCLI/WaxCLICommand.swift"
OPENCLAW_PKG="$ROOT/Resources/openclaw/wax-memory-plugin"
OPENCODE_PKG="$ROOT/.pi/extensions/wax-agents"
HOMEBREW_FORMULA="$ROOT/Resources/npm/waxmcp/homebrew-wax/Formula/wax.rb"
HERMES_README="$ROOT/Resources/hermes/README.md"
HERMES_PLUGIN="$ROOT/Resources/hermes/wax-memory-plugin"
HERMES_NPM_PLUGIN="$ROOT/Resources/npm/waxmcp/plugins/hermes"
OPENCLAW_NPM_PKG="$ROOT/Resources/npm/waxmcp/plugins/openclaw"

JSON=false
QUIET=false

# ── Helpers ─────────────────────────────────────────────────────────────────
usage() {
  echo "Usage: scripts/validate-congruency.sh [--json] [--quiet]"
  echo "  --json:  output machine-parseable JSON"
  echo "  --quiet: only output on failure"
  exit 2
}

# Read version from package.json
read_pkg_version() {
  node -p "require('$1/package.json').version" 2>/dev/null || echo "NOT_FOUND"
}

# Read version from main.swift
read_swift_version() {
  grep -oE 'static let version = "[0-9]+\.[0-9]+\.[0-9]+"' "$SERVER_SWIFT" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || echo "NOT_FOUND"
}

# Read version from wax-cli ArgumentParser configuration
read_cli_version() {
  # wax-cli --version derives from WaxReleaseInfo.version; a literal here is drift.
  if grep -Fq 'version: WaxReleaseInfo.version' "$CLI_SWIFT"; then read_swift_version; else echo "NOT_FOUND"; fi
}

# Read waxmcp dependency from OpenClaw plugin
read_openclaw_dep() {
  node -p "require('$OPENCLAW_PKG/package.json').dependencies.waxmcp" 2>/dev/null || echo "NOT_FOUND"
}

# Read the "version" field of any JSON manifest
read_json_version() {
  node -p "require('$1').version" 2>/dev/null || echo "NOT_FOUND"
}

# Read version from Homebrew formula URL
read_homebrew_version() {
  grep -oE 'waxmcp-v[0-9]+\.[0-9]+\.[0-9]+' "$HOMEBREW_FORMULA" | sed 's/waxmcp-v//' | head -n1 || echo "NOT_FOUND"
}

# ── Argument parsing ────────────────────────────────────────────────────────
for arg in "$@"; do
  case "$arg" in
    --json) JSON=true ;;
    --quiet) QUIET=true ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

# ── Read all versions ───────────────────────────────────────────────────────
NPM_VERSION=$(read_pkg_version "$NPM_PKG")
SWIFT_VERSION=$(read_swift_version)
CLI_VERSION=$(read_cli_version)
OPENCLAW_VERSION=$(read_pkg_version "$OPENCLAW_PKG")
OPENCLAW_DEP=$(read_openclaw_dep)
HOMEBREW_VERSION=$(read_homebrew_version)
OPENCODE_VERSION=$(read_pkg_version "$OPENCODE_PKG")

# ── Determine canonical version ─────────────────────────────────────────────
# The npm package is the primary surface
CANONICAL="$NPM_VERSION"

# ── Check congruency ────────────────────────────────────────────────────────
CONGRUENT=true
MISMATCHES=()

if [[ "$SWIFT_VERSION" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("swift:$SWIFT_VERSION")
fi

if [[ "$CLI_VERSION" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("cli:$CLI_VERSION")
fi

if [[ "$OPENCLAW_VERSION" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("openclaw:$OPENCLAW_VERSION")
fi

if [[ "$OPENCLAW_DEP" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("openclaw-dep:$OPENCLAW_DEP")
fi

if [[ "$HOMEBREW_VERSION" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("homebrew:$HOMEBREW_VERSION")
fi

# `.pi/` is gitignored after public-repo hygiene. Skip OpenCode unless a
# local checkout still has the private extension package.
if [[ -f "$OPENCODE_PKG/package.json" && "$OPENCODE_VERSION" != "$CANONICAL" ]]; then
  CONGRUENT=false
  MISMATCHES+=("opencode:$OPENCODE_VERSION")
fi

# Check Hermes README version references
if [[ -f "$HERMES_README" ]]; then
  HERMES_VERSION=$(grep -oE 'waxmcp@(v?[0-9]+\.[0-9]+\.[0-9]+)' "$HERMES_README" | sed 's/waxmcp@//' | sed 's/^v//' | head -n1 || echo "NOT_FOUND")
  if [[ "$HERMES_VERSION" != "$CANONICAL" ]]; then
    CONGRUENT=false
    MISMATCHES+=("hermes-readme:$HERMES_VERSION")
  fi
fi

# Check Hermes plugin version
if [[ -f "$HERMES_PLUGIN/plugin.yaml" ]]; then
  HERMES_PLUGIN_VERSION=$(grep -oE 'version: [0-9]+\.[0-9]+\.[0-9]+' "$HERMES_PLUGIN/plugin.yaml" | sed 's/version: //' | head -n1 || echo "NOT_FOUND")
  if [[ "$HERMES_PLUGIN_VERSION" != "$CANONICAL" ]]; then
    CONGRUENT=false
    MISMATCHES+=("hermes-plugin:$HERMES_PLUGIN_VERSION")
  fi
fi

# Surfaces inside the shipped plugin trees (canonical and npm copies): the Hermes
# client version sent to the server and pip metadata, the OpenClaw manifests,
# and the bundled OpenClaw package and its waxmcp dependency.
PLUGIN_SURFACES=()
for tree in "$HERMES_PLUGIN" "$HERMES_NPM_PLUGIN"; do
  label="hermes"
  [[ "$tree" == "$HERMES_NPM_PLUGIN" ]] && label="hermes-npm"
  PLUGIN_SURFACES+=(
    "$label-client:$(sed -nE 's/^PLUGIN_VERSION = "([^"]+)"$/\1/p' "$tree/hermes_wax_memory.py" 2>/dev/null | head -n1 || true)"
    "$label-pyproject:$(sed -nE 's/^version = "([^"]+)"$/\1/p' "$tree/pyproject.toml" 2>/dev/null | head -n1 || true)"
  )
done
PLUGIN_SURFACES+=(
  "hermes-npm-plugin:$(grep -oE 'version: [0-9]+\.[0-9]+\.[0-9]+' "$HERMES_NPM_PLUGIN/plugin.yaml" 2>/dev/null | sed 's/version: //' | head -n1 || true)"
  "openclaw-manifest:$(read_json_version "$OPENCLAW_PKG/openclaw.plugin.json")"
  "openclaw-npm-manifest:$(read_json_version "$OPENCLAW_NPM_PKG/openclaw.plugin.json")"
  "openclaw-npm:$(read_pkg_version "$OPENCLAW_NPM_PKG")"
  "openclaw-npm-dep:$(node -p "require('$OPENCLAW_NPM_PKG/package.json').dependencies.waxmcp" 2>/dev/null || echo "NOT_FOUND")"
)
# Swift package install snippets (SwiftPM resolves the plain `<version>` tag).
for doc in README.md Resources/locales/README.{es,fr,ja,ko,pt,zh-CN}.md \
  Sources/Wax/Wax.docc/Articles/GettingStarted.md \
  Resources/website/docs/ios/getting-started.md Resources/skills/public/wax/SKILL.md; do
  PLUGIN_SURFACES+=("swiftpm-$doc:$(sed -nE 's|.*christopherkarani/Wax\.git", from: "([^"]+)".*|\1|p' "$ROOT/$doc" 2>/dev/null | head -n1 || true)")
done
PLUGIN_SURFACES+=("swiftpm-xcode-project:$(sed -nE 's|.*minimumVersion = ([0-9.]+);.*|\1|p' "$ROOT/Resources/skills/public/wax/references/xcode-project.md" | head -n1)")
for surface in "${PLUGIN_SURFACES[@]}"; do
  if [[ "${surface#*:}" != "$CANONICAL" ]]; then
    CONGRUENT=false
    MISMATCHES+=("$surface")
  fi
done

# ── Output ──────────────────────────────────────────────────────────────────
if [[ "$JSON" == true ]]; then
  # Build JSON output
  echo "{"
  echo "  \"congruent\": $CONGRUENT,"
  echo "  \"canonical\": \"$CANONICAL\","
  echo "  \"versions\": {"
  echo "    \"npm\": \"$NPM_VERSION\","
  echo "    \"swift\": \"$SWIFT_VERSION\","
  echo "    \"cli\": \"$CLI_VERSION\","
  echo "    \"openclaw\": \"$OPENCLAW_VERSION\","
  echo "    \"openclaw-dep\": \"$OPENCLAW_DEP\","
  echo "    \"homebrew\": \"$HOMEBREW_VERSION\","
  echo "    \"opencode\": \"$OPENCODE_VERSION\","
  echo "    \"hermes\": \"${HERMES_VERSION:-NOT_FOUND}\""
  echo "  },"
  if [[ ${#MISMATCHES[@]} -gt 0 ]]; then
    echo -n "  \"mismatches\": ["
    first=true
    for m in "${MISMATCHES[@]}"; do
      if [[ "$first" == true ]]; then
        first=false
      else
        echo -n ", "
      fi
      echo -n "\"$m\""
    done
    echo "]"
  else
    echo "  \"mismatches\": []"
  fi
  echo "}"
else
  # Human-readable output
  if [[ "$CONGRUENT" == true ]]; then
    if [[ "$QUIET" == false ]]; then
      echo "✅ All version surfaces are congruent at $CANONICAL"
    fi
  else
    if [[ "$QUIET" == false ]]; then
      echo "❌ Version incongruency detected"
      echo ""
      printf "  %-20s │ %-10s │ %s\n" "Surface" "Version" "Status"
      printf "  %-20s ├ %-10s ┼ %s\n" "$(printf '%*s' 20 '' | tr ' ' '-')" "$(printf '%*s' 10 '' | tr ' ' '-')" "$(printf '%*s' 8 '' | tr ' ' '-')"

      surfaces=("npm:$NPM_VERSION" "swift:$SWIFT_VERSION" "cli:$CLI_VERSION" "openclaw:$OPENCLAW_VERSION" "openclaw-dep:$OPENCLAW_DEP" "homebrew:$HOMEBREW_VERSION")
      if [[ -f "$OPENCODE_PKG/package.json" ]]; then
        surfaces+=("opencode:$OPENCODE_VERSION")
      fi
      surfaces+=("hermes-readme:${HERMES_VERSION:-NOT_FOUND}" "hermes-plugin:${HERMES_PLUGIN_VERSION:-NOT_FOUND}")
      surfaces+=("${PLUGIN_SURFACES[@]}")
      for surface in "${surfaces[@]}"; do
        name="${surface%%:*}"
        version="${surface#*:}"
        if [[ "$version" == "$CANONICAL" ]]; then
          status="✅"
        else
          status="❌ expected $CANONICAL"
        fi
        printf "  %-20s │ %-10s │ %s\n" "$name" "$version" "$status"
      done
      echo ""
      echo "Run scripts/bump-version.sh $CANONICAL to align all surfaces."
    fi
  fi
fi

# Exit with appropriate code
if [[ "$CONGRUENT" == true ]]; then
  exit 0
else
  exit 1
fi
