# WAX

[![Discord](https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fdiscord.com%2Fapi%2Fv10%2Finvites%2FNHgNh7HJ6M%3Fwith_counts%3Dtrue&query=%24.approximate_presence_count&suffix=%20online&logo=discord&label=Discord&color=5865F2)](https://discord.gg/NHgNh7HJ6M)

One shared memory for your entire agent team.

Grok Bot, Claude Code, Codex, Cursor, and any other MCP-compatible agent read
and write the same durable store: a single `.wax` file on your machine.
Decisions, facts, and session handoffs survive across agents, sessions, tools,
and reboots.

WAX is local, portable, and inspectable. No cloud account, no hosted database.
MCP is just the transport your agents use to reach the store; the product is
the shared memory itself.

## Install

```bash
npx -y waxmcp@latest mcp serve
```

This starts a WAX MCP server over stdio against `~/.wax/memory.wax`. Register
that command as an MCP server in your agent host and it gets the daily tool set:
`remember`, `recall`, `correct`, `forget`, `stats`. Set `WAX_MCP_TOOLS=legacy` for the previous
eight-tool playbook. Set `WAX_MCP_TOOLS=full` for the rest.

Running more than one agent at a time? Start exactly one HTTP server and point
every host at the same URL:

```bash
npx -y waxmcp@latest \
  --transport http \
  --http-host 127.0.0.1 \
  --http-port 3000 \
  --http-endpoint /mcp
```

A second server pointed at the same `.wax` file will hit the store lock, so one
shared HTTP endpoint is the right shape for multi-agent setups.

## How it works

```
Claude Code ─┐
Codex ───────┤
Cursor ──────┼─→  WAX runtime  ─→  one ~/.wax/memory.wax file
Grok Bot ────┘     (MCP stdio
                    or HTTP)
```

Every agent connects through MCP. Every tool call lands in the same runtime,
which serializes access to a single `.wax` file. What that buys you:

- **Shared context across agents.** A decision written by one agent is
  retrievable by every other agent on the machine.
- **Persistence across sessions.** Memory outlives chats, restarts, and tool
  switches by default.
- **User-owned storage.** One plain file under your home directory. Inspect it,
  back it up, sync it with iCloud or AirDrop, delete it whenever you like.
- **No cloud account required.** Everything runs locally on your hardware.
- **Portable across hosts.** Any MCP-compatible client works against the same
  endpoint, so swapping agents never means migrating memory.

WAX complements each host's native scratchpad memory. It does not replace it.

## Agent team example

One agent records a decision. Another agent, days later in a different repo,
retrieves it.

Monday, Claude Code closes out a refactor:

```json
{
  "tool": "remember",
  "arguments": {
    "content": "Decision: auth middleware runs before rate limiting in shop-api. Reversing them breaks checkout tests.",
    "project": "shop-api",
    "memory_type": "decision",
    "durability": "durable"
  }
}
```

Thursday, Codex debugs checkout from another workspace:

```json
{
  "tool": "recall",
  "arguments": {
    "query": "middleware order auth rate limit",
    "project": "shop-api"
  }
}
```

The response contains Monday's decision with its provenance. Nobody re-derives
the middleware order or argues with a stale assumption.

## Wiring up your hosts

Host-by-host configuration for Claude Code, Codex, Cursor, Hermes, and generic
MCP clients lives in
[Resources/docs/wax-mcp-hosts.md](https://github.com/christopherkarani/Wax/blob/main/Resources/docs/wax-mcp-hosts.md).

Hermes is one native surface: `memory.provider: wax-memory`. Do not add
`wax-memory` to `plugins.enabled`. Do not also register `mcp_servers.wax`.
Native tools are `wax_remember` / `wax_recall` / `wax_stats` with no
model-visible Wax UUID. Omit `mode` unless you need an override. Omit `scope`
for current-project recall; pass `scope=global` for person facts. Empty
project recall is a miss. Global is not an authorization boundary.

### Claude Code

Install the Claude Code plugin: MCP server, SessionStart prime, and this
package's `wax-mcp` skill in one step. It runs the runtime `waxmcp install`
staged, or stages this package's pinned runtime on first session.

```bash
claude plugin marketplace add christopherkarani/Wax --sparse .claude-plugin Resources/claude-plugin
claude plugin install wax@wax-plugins
```

Without the plugin, from a Wax checkout, `wax-cli` is the registrar:

```bash
swift run --traits MCPServer wax-cli mcp install --scope user
```

That command stages the runtime under `~/.local/share/waxmcp`, registers the
server with Claude Code via `claude mcp add`, stages the operator skill to
`~/.local/share/waxmcp/skills/wax-mcp`, and copies it into
`~/.claude/skills/wax-mcp` when no skill is there yet. To copy it yourself:

```bash
mkdir -p ~/.claude/skills && cp -R ~/.local/share/waxmcp/skills/wax-mcp ~/.claude/skills/
```

If you already run the shared HTTP server, register the URL instead of stdio.
The hosts doc shows the exact snippet per host.

Two skills ship in this ecosystem. `wax-mcp` is the operator playbook for using
the memory tools. The separate `wax` skill (in the monorepo) covers Swift
framework integration.

## Launcher reference

`waxmcp` wraps the native binaries (`wax-mcp` server and `wax-cli`) and resolves
them in this order:

1. `$WAX_MCP_BIN` or `$WAX_CLI_BIN`
2. The installed runtime under `$WAX_MCP_INSTALL_ROOT` (default `~/.local/share/waxmcp`)
3. Bundled `dist/darwin-arm64/` binaries
4. Same-named binary on `PATH`

The launcher never runs `./.build/debug/<binary>` from the current directory.
To use a source build, run `waxmcp install --build` from the Wax checkout or
point `WAX_MCP_BIN` / `WAX_CLI_BIN` at the binary.

| Command | Purpose |
|---|---|
| `npx -y waxmcp@latest mcp serve` | Serve MCP over stdio |
| `npx -y waxmcp@latest --transport http ...` | Serve MCP over HTTP for multi-agent setups (do not run this if LaunchAgent `ai.wax.mcp-http` already owns `:3000`) |
| `npx -y waxmcp@latest doctor` | Validate a local stdio runtime and the daily tool surface (`mcp doctor` is the same check via wax-cli) |
| `npx -y waxmcp@latest vector-health` | Check the shared HTTP server; green only when `vectorSearchEnabled` and `queryEmbeddingAvailable` are both true |
| `npx -y waxmcp@latest task-state-migrate --direct-store --store-path ~/.wax/memory.wax --destination-path /tmp/repaired.wax --dry-run` | Report and repair legacy durable `task_state` frames into a distinct, complete store copy |
| `npx -y waxmcp@latest install` | Stage runtime, skill, Hermes provider copy, checksum manifest, and `bin/start-wax-mcp-http.sh` (does not write a LaunchAgent) |
| `npx -y waxmcp@latest install --wire-hooks` | Also merge Wax host hooks (SessionStart prime) into claude/codex/grok configs; `--dry-run` previews the merge without writing |
| `wax-cli mcp wire-hooks --host claude --config ~/.claude/settings.json --with-capture` | Also capture Claude Code sessions with zero LLM calls (tool use, last reply, compaction summary) and save a handoff on SessionEnd |
| `npx -y waxmcp@latest install-hermes-plugin` | Reuse or restage that runtime and copy the native provider to `$HERMES_HOME/plugins/wax-memory` |
| `npx -y waxmcp@latest install-openclaw-plugin` | Print OpenClaw plugin install steps |
| `npx -y waxmcp@latest install-all-plugins` | Install bundled host plugins (still set `memory.provider: wax-memory`; never `plugins.enabled`) |

### Configuration

| Setting | How |
|---|---|
| Store path | `--store-path <path>` (default `~/.wax/memory.wax`) |
| Embedder | `--embedder auto` (default in both raw and staged launchers), `minilm`, `e5` or `arctic`. `auto` gives new stores e5, unless a store the broker serves (the store, its session stores or the corpus store) is bound to MiniLM; then new stores follow MiniLM so one recall never mixes embedders. Existing stores keep the embedder that wrote them |
| Text-only mode | `--no-embedder` |
| Recall reranking | On by default: hybrid `recall` reranks its top 20 merged hits with the bundled MiniLM cross-encoder. `--no-rerank` keeps the broker's merged order |
| Binary override | `WAX_MCP_BIN` / `WAX_CLI_BIN` environment variables |
| Endpoint override | `WAX_MCP_HTTP_PORT` / `WAX_MCP_HTTP_ENDPOINT` (used by `vector-health`) |
| HTTP auth token | `--http-auth-token <token>` or `WAX_MCP_HTTP_AUTH_TOKEN`. Once set, every HTTP request must send `Authorization: Bearer <token>`, loopback included; required for non-loopback binds. `vector-health` and the Hermes plugin read `WAX_MCP_HTTP_AUTH_TOKEN` |

Vector search needs both binaries built with embedder traits; the bundled npm
artifacts already are. Without an embedder, search runs text-only.

### Filesystem paths

The MCP tools that touch the filesystem take absolute paths and refuse
anything outside an allowed root (`path_not_allowed`):

- `markdown_export` / `markdown_sync`: the store directory, the session root,
  roots the host advertises over MCP `roots/list`, and, for stdio servers
  only, the server's working directory (hosts launch stdio servers inside the
  workspace they serve). A shared HTTP server never trusts its own working
  directory.
- `task_state_migrate`: a `.wax` file inside the store directory. An
  existing file is only replaced when it is already a Wax store.

Use `wax-cli` for exports to other locations.

### Prove HTTP and Hermes

After `install`, keep **one** HTTP writer. If LaunchAgent `ai.wax.mcp-http`
is loaded, restart it; otherwise run the staged launcher:

```bash
launchctl kickstart -k "gui/$(id -u)/ai.wax.mcp-http"
# or: ~/.local/share/waxmcp/bin/start-wax-mcp-http.sh

npx -y waxmcp@latest vector-health
npx -y waxmcp@latest doctor
```

Hermes, after `install-hermes-plugin` from this package:

```bash
hermes config set memory.provider wax-memory
hermes wax-memory doctor
hermes plugins doctor wax-memory
```

`hermes wax-memory` registers `status`, `doctor`, and `config` only. If
argparse rejects `wax-memory` or Plugin Doctor cannot import
`hermes_wax_memory`, re-run `install-hermes-plugin` — do not add
`wax-memory` to `plugins.enabled`. Degraded `vector-health` is the same
recovery: reinstall, restart the LaunchAgent or launcher, rerun the check.

## Platform support

The bundled npm runtime ships `darwin-arm64` artifacts (Apple Silicon). Intel
Mac builds are not packaged because MetalANNS Float16 requires Apple Silicon.
The underlying server builds from source on macOS and Linux, including HTTP
transport for gateway deployments.

## Local development

```bash
cd /path/to/Wax
swift build --product wax-cli --traits MCPServer
swift build --product wax-mcp --traits MCPServer
export WAX_CLI_BIN=/path/to/Wax/.build/debug/wax-cli
npx --yes ./Resources/npm/waxmcp mcp doctor
```

## Maintainers

Release with the version sync script. It bumps `package.json`, the MCP server
version, and the CLI version together, then rebuilds the Darwin binaries:

```bash
cd /path/to/Wax
./Resources/scripts/release-waxmcp.sh 0.1.33
git add Resources/npm/waxmcp/package.json Sources/Wax/WaxReleaseInfo.swift Resources/npm/waxmcp/dist
git commit -m "release: bump waxmcp version"
```

Pushing tag `waxmcp-v<version>` triggers the publish workflow
(`.github/workflows/release-waxmcp.yml`). That workflow also finalizes the
Homebrew formula `sha256` from the GitHub tag archive and commits it back to
`main`. Set repository secret `HOMEBREW_TAP_TOKEN` (PAT with `contents: write`
on `christopherkarani/homebrew-wax`) to sync the external tap automatically.
`package.json` and `Sources/Wax/WaxReleaseInfo.swift` must stay in lockstep; CI
checks that before publishing. Dist artifacts carry `sha256` checksums,
verified at pack time by `scripts/verify-dist.mjs`.
