#!/usr/bin/env bash
# Contract and behavior tests for the Claude Code plugin in Resources/claude-plugin/wax.
# Portable bash + node; runs `claude plugin validate --strict` when the claude CLI is present.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
PLUGIN_DIR="$ROOT_DIR/Resources/claude-plugin/wax"
MARKETPLACE="$ROOT_DIR/.claude-plugin/marketplace.json"
LAUNCHER="$PLUGIN_DIR/scripts/wax-plugin"
PACKAGE_JSON="$ROOT_DIR/Resources/npm/waxmcp/package.json"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -f "$PLUGIN_DIR/.claude-plugin/plugin.json" ]] || fail "plugin manifest is missing"
[[ -f "$PLUGIN_DIR/.mcp.json" ]] || fail "plugin .mcp.json is missing"
[[ -f "$PLUGIN_DIR/hooks/hooks.json" ]] || fail "plugin hooks/hooks.json is missing"
[[ -x "$LAUNCHER" ]] || fail "scripts/wax-plugin must be executable"
[[ ! -e "$PLUGIN_DIR/bin" ]] || fail "a top-level bin/ keeps the plugin off claude.ai and Cowork"
sh -n "$LAUNCHER" || fail "scripts/wax-plugin has a syntax error"

# --- Manifest, marketplace, MCP and hooks contracts -------------------------
node - "$ROOT_DIR" <<'NODE' || fail "plugin JSON contract"
const fs = require("fs");
const path = require("path");
const root = process.argv[2];
const plugin = path.join(root, "Resources/claude-plugin/wax");
const read = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
const die = (msg) => { console.error(msg); process.exit(1); };

const manifest = read(path.join(plugin, ".claude-plugin/plugin.json"));
const pkg = read(path.join(root, "Resources/npm/waxmcp/package.json"));
if (manifest.name !== "wax") die("plugin name must stay 'wax' (renaming breaks installs)");
if (manifest.version !== pkg.version) die(`plugin.json version ${manifest.version} != waxmcp ${pkg.version}`);
if ("engines" in manifest) die("engines makes Claude Code before 2.1.76 reject the manifest");

const launcher = fs.readFileSync(path.join(plugin, "scripts/wax-plugin"), "utf8");
const pinned = launcher.match(/^WAX_PLUGIN_VERSION="([^"]+)"$/m);
if (!pinned || pinned[1] !== pkg.version) die("scripts/wax-plugin WAX_PLUGIN_VERSION must match waxmcp version");

const market = read(path.join(root, ".claude-plugin/marketplace.json"));
const entry = (market.plugins || []).find((p) => p.name === manifest.name);
if (!entry) die("marketplace.json must list the wax plugin under its manifest name");
if (entry.source !== "./Resources/claude-plugin/wax") die("marketplace source must be ./Resources/claude-plugin/wax");
for (const key of ["commands", "agents", "skills", "hooks", "outputStyles", "themes", "version"]) {
  if (key in entry) die(`marketplace entry must not set ${key}; plugin.json is the authority`);
}

const mcp = read(path.join(plugin, ".mcp.json"));
const server = (mcp.mcpServers || {}).wax;
if (!server) die(".mcp.json must declare the wax server (tools: mcp__plugin_wax_wax__*)");
if (server.command !== "${CLAUDE_PLUGIN_ROOT}/scripts/wax-plugin") die("wax server must launch scripts/wax-plugin");
if (JSON.stringify(server.args) !== JSON.stringify(["serve"])) die("wax server args must be [\"serve\"]");

const hooks = read(path.join(plugin, "hooks/hooks.json")).hooks;
if (!hooks) die("hooks/hooks.json must wrap events in a top-level hooks key");
const commands = [];
for (const [event, groups] of Object.entries(hooks)) {
  for (const group of groups) {
    for (const handler of group.hooks || []) {
      if (handler.type !== "command") die(`${event}: Wax hooks are command hooks`);
      if (!handler.command.startsWith('"${CLAUDE_PLUGIN_ROOT}/scripts/wax-plugin" ')) {
        die(`${event}: hook must call the quoted plugin launcher: ${handler.command}`);
      }
      if (!handler.async && !(handler.timeout > 0)) die(`${event}: blocking hook needs a timeout`);
      commands.push(`${event} ${handler.command.split('" ')[1]}`);
    }
  }
}
for (const required of [
  "SessionStart hook prime",
  "SessionStart ensure-runtime",
  "UserPromptSubmit hook prime",
  "PreToolUse hook file-context",
  "PostToolUse hook capture",
  "Stop hook capture",
  "PostCompact hook capture",
  "SessionEnd hook checkpoint",
]) {
  if (!commands.includes(required)) die(`hooks.json is missing: ${required}`);
}
const prime = hooks.SessionStart.flatMap((g) => g.hooks).find((h) => h.command.endsWith(" hook prime"));
const prefetch = hooks.UserPromptSubmit.flatMap((g) => g.hooks).find((h) => h.command.endsWith(" hook prime"));
const readHook = hooks.PreToolUse.find((g) => g.hooks.some((h) => h.command.endsWith(" hook file-context")));
if (readHook.matcher !== "Read") die("file-context must only run before Read");
if (prefetch.async || !(prefetch.timeout >= 4)) die("prompt prefetch must be synchronous with a timeout of at least 4s (2s probe)");
if (prime.async) die("the prime hook must be synchronous so its context reaches the session");
if (prime.timeout < 12) die("prime hook timeout must cover the prime runner's 10s deadline");
for (const event of ["PostToolUse", "Stop", "PostCompact"]) {
  for (const handler of hooks[event].flatMap((g) => g.hooks)) {
    if (handler.command.endsWith(" hook capture") && handler.async !== true) die(`${event}: capture must be async`);
  }
}
NODE

# --- Skill copies stay byte-identical ---------------------------------------
diff -r "$ROOT_DIR/Resources/skills/public/wax-mcp" "$PLUGIN_DIR/skills/wax-mcp" >/dev/null \
  || fail "plugin skills/wax-mcp drifted from Resources/skills/public/wax-mcp"
diff -r "$ROOT_DIR/Resources/skills/public/wax-mcp" "$ROOT_DIR/Resources/npm/waxmcp/skills/wax-mcp" >/dev/null \
  || fail "npm skills/wax-mcp drifted from Resources/skills/public/wax-mcp"
if grep -rn "claude install-skill" "$ROOT_DIR/Resources/skills/public/wax-mcp" "$ROOT_DIR/README.md" "$ROOT_DIR/Resources/docs" >/dev/null; then
  fail "'claude install-skill' is not a Claude Code command; point at the plugin instead"
fi

# --- Release version sync covers the plugin ---------------------------------
grep -Fq 'Resources/claude-plugin/wax' "$ROOT_DIR/Resources/scripts/sync-waxmcp-version.sh" \
  || fail "sync-waxmcp-version.sh must bump the Claude plugin version"

# --- Launcher behavior with fake binaries -----------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
VERSION="$(node -p "require('$PACKAGE_JSON').version")"

make_fake() {
  # make_fake <path> <label>: prints "<label> <argv...>" and, for npx, the install root.
  mkdir -p "$(dirname "$1")"
  cat >"$1" <<EOF
#!/bin/sh
echo "$2 \$* root=\${WAX_MCP_INSTALL_ROOT:-unset}"
EOF
  chmod +x "$1"
}

run() {
  # run <home> <path> [env...] -- <launcher args...>
  local home="$1" path="$2"
  shift 2
  local envs=()
  while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  env -i HOME="$home" PATH="$path" WAX_PLUGIN_PLATFORM=darwin-arm64 "${envs[@]}" sh "$LAUNCHER" "$@"
}

BASE_PATH="/usr/bin:/bin"

# No binaries anywhere: hooks are a silent no-op.
H="$WORK/empty"; mkdir -p "$H"
out="$(run "$H" "$BASE_PATH" -- hook prime)" || fail "hook must exit 0 without wax-cli"
[[ -z "$out" ]] || fail "hook must print nothing without wax-cli, got: $out"

# Hook dispatches to wax-cli run-hook with the role and extra args.
H="$WORK/cli"; mkdir -p "$H/bin"
make_fake "$H/bin/wax-cli" wax-cli
out="$(run "$H" "$H/bin:$BASE_PATH" -- hook prime --store-path /tmp/x.wax)"
[[ "$out" == "wax-cli mcp run-hook --host claude --role prime --store-path /tmp/x.wax root=unset" ]] \
  || fail "hook dispatch: $out"

# Homebrew names wax-cli `waxmcp`.
H="$WORK/brew"; mkdir -p "$H/bin"
make_fake "$H/bin/waxmcp" waxmcp
out="$(run "$H" "$H/bin:$BASE_PATH" -- hook prime)"
[[ "$out" == "waxmcp mcp run-hook --host claude --role prime root=unset" ]] || fail "brew fallback: $out"

# A role already wired by `wax-cli mcp wire-hooks` is skipped; others still run.
mkdir -p "$H/.claude"
cat >"$H/.claude/settings.json" <<'EOF'
{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"/x/wax-cli mcp run-hook --host claude --role prime --wax-hook 1"}]}]}}
EOF
out="$(run "$H" "$H/bin:$BASE_PATH" -- hook prime)"
[[ -z "$out" ]] || fail "wired prime must be skipped, got: $out"
out="$(run "$H" "$H/bin:$BASE_PATH" -- hook capture)"
[[ "$out" == waxmcp*"--role capture"* ]] || fail "unwired role must run: $out"
out="$(run "$H" "$H/bin:$BASE_PATH" WAX_PLUGIN_FORCE_HOOKS=1 -- hook prime)"
[[ "$out" == waxmcp*"--role prime"* ]] || fail "WAX_PLUGIN_FORCE_HOOKS must override: $out"

# serve: staged runtime wins over PATH, and gets --embedder auto unless given one.
H="$WORK/serve"; mkdir -p "$H/bin"
make_fake "$H/bin/wax-mcp" path-wax-mcp
make_fake "$H/.local/share/waxmcp/runtime/darwin-arm64/wax-mcp" staged-wax-mcp
out="$(run "$H" "$H/bin:$BASE_PATH" -- serve)"
[[ "$out" == "staged-wax-mcp --embedder auto root=unset" ]] || fail "serve staged: $out"
out="$(run "$H" "$H/bin:$BASE_PATH" -- serve --no-embedder)"
[[ "$out" == "staged-wax-mcp --no-embedder root=unset" ]] || fail "serve --no-embedder: $out"
out="$(run "$H" "$H/bin:$BASE_PATH" "WAX_MCP_BIN=$H/bin/wax-mcp" -- serve)"
[[ "$out" == "path-wax-mcp --embedder auto root=unset" ]] || fail "WAX_MCP_BIN override: $out"

# The plugin-data runtime is used only when its version marker matches.
D="$H/data"
make_fake "$D/waxmcp/runtime/darwin-arm64/wax-mcp" data-wax-mcp
echo "0.0.1" >"$D/waxmcp/plugin-runtime-version"
out="$(run "$H" "$H/bin:$BASE_PATH" "CLAUDE_PLUGIN_DATA=$D" -- serve)"
[[ "$out" == staged-wax-mcp* ]] || fail "stale plugin-data runtime must be ignored: $out"
echo "$VERSION" >"$D/waxmcp/plugin-runtime-version"
out="$(run "$H" "$H/bin:$BASE_PATH" "CLAUDE_PLUGIN_DATA=$D" -- serve)"
[[ "$out" == data-wax-mcp* ]] || fail "current plugin-data runtime must win: $out"

# Nothing installed: serve falls back to the pinned npm package.
H="$WORK/npx"; mkdir -p "$H/bin"
make_fake "$H/bin/npx" npx
out="$(run "$H" "$H/bin:$BASE_PATH" -- serve)"
[[ "$out" == "npx -y waxmcp@$VERSION mcp serve root=unset" ]] || fail "npx fallback: $out"

# ensure-runtime stages the pinned package into plugin data, once.
D="$H/data"
cat >"$H/bin/npx" <<'EOF'
#!/bin/sh
echo "npx $*" >>"$HOME/npx.log"
mkdir -p "$WAX_MCP_INSTALL_ROOT"
EOF
chmod +x "$H/bin/npx"
run "$H" "$H/bin:$BASE_PATH" "CLAUDE_PLUGIN_DATA=$D" -- ensure-runtime
[[ "$(cat "$H/npx.log")" == "npx -y waxmcp@$VERSION install" ]] || fail "ensure-runtime npx call: $(cat "$H/npx.log")"
[[ "$(cat "$D/waxmcp/plugin-runtime-version")" == "$VERSION" ]] || fail "ensure-runtime must record the staged version"
run "$H" "$H/bin:$BASE_PATH" "CLAUDE_PLUGIN_DATA=$D" -- ensure-runtime
[[ "$(wc -l <"$H/npx.log" | tr -d ' ')" == "1" ]] || fail "ensure-runtime must not reinstall a current runtime"
[[ ! -d "$D/.ensure-runtime.lock" ]] || fail "ensure-runtime must release its lock"

# ensure-runtime is a no-op off Apple Silicon and when the user staged a runtime.
H2="$WORK/linux"; mkdir -p "$H2/bin"; cp "$H/bin/npx" "$H2/bin/npx"
env -i HOME="$H2" PATH="$H2/bin:$BASE_PATH" WAX_PLUGIN_PLATFORM=linux-x64 CLAUDE_PLUGIN_DATA="$H2/data" \
  sh "$LAUNCHER" ensure-runtime
[[ ! -f "$H2/npx.log" ]] || fail "ensure-runtime must not run npx off darwin-arm64"
make_fake "$H2/.local/share/waxmcp/runtime/darwin-arm64/wax-mcp" staged
run "$H2" "$H2/bin:$BASE_PATH" "CLAUDE_PLUGIN_DATA=$H2/data" -- ensure-runtime
[[ ! -f "$H2/npx.log" ]] || fail "ensure-runtime must reuse a user-staged runtime"

# --- Authoritative manifest validation, when the CLI is available -----------
if command -v claude >/dev/null 2>&1; then
  claude plugin validate --strict "$PLUGIN_DIR" >/dev/null || fail "claude plugin validate (plugin)"
  claude plugin validate --strict "$ROOT_DIR" >/dev/null || fail "claude plugin validate (marketplace)"
else
  echo "claude_plugin_tests: claude CLI not found; skipped 'claude plugin validate'"
fi

echo "claude_plugin_tests: ok"
