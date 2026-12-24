# Wax MCP Setup

## Pick a host

- **Claude Code only:** the Claude Code plugin below (stdio, hooks, and skill in one install).
- **Codex, Cursor, Hermes, or more than one client:** one shared HTTP server, then a per-host snippet. See [wax-mcp-hosts.md](wax-mcp-hosts.md).

## Claude Code plugin (recommended)

```bash
claude plugin marketplace add christopherkarani/Wax --sparse .claude-plugin Resources/claude-plugin
claude plugin install wax@wax-plugins
```

The plugin bundles the `wax` MCP server (`plugin:wax:wax` in `/mcp`), a
SessionStart hook that primes each session with recalled memory, and the
`wax-mcp` operator skill (`/wax:wax-mcp`). It uses a runtime you already
staged (`npx -y waxmcp@latest install`, Homebrew, or `WAX_MCP_BIN`), and
otherwise stages the pinned `waxmcp` runtime into the plugin's data directory
on first session. Details and migration from `wax-cli mcp install`:
[Resources/claude-plugin/wax/README.md](../claude-plugin/wax/README.md).

## One-command install into Claude Code (without the plugin)

From a checkout (this is the real Claude registrar):

```bash
swift run --traits MCPServer wax-cli mcp install --scope user
```

This will:

1. Build or stage `wax-mcp` (bundled npm runtime is staged into a stable path)
2. Register a `wax` MCP server entry in Claude Code against the resolved `wax-mcp` binary
3. Configure default store paths under `~/.wax`
4. Stage the **wax-mcp operator skill** under `~/.local/share/waxmcp/skills/wax-mcp`
5. Copy that staged skill into `~/.claude/skills/wax-mcp` (`$CLAUDE_CONFIG_DIR/skills` when set) if no skill is there yet
6. Print a pasteable `CLAUDE.md` / `AGENTS.md` project-rules block as fallback

Skip skill staging with `--skip-skill` if you only want the MCP server.

The npm launcher (`npx waxmcp`) **serves** MCP. It does not implement `mcp install --scope`. Use `wax-cli mcp install` for Claude, or [wax-mcp-hosts.md](wax-mcp-hosts.md) for everyone else.

## How agents learn the playbook

### Keep checkpoint responses small

`compact_context` (legacy/full profiles) returns budgeted `compacted_text` and
memory references for follow-up reads. Its default response omits the full
source bodies and repeated previews; use `memory_get` (legacy/full) with a
returned `memory_id` to read a complete memory. `token_budget` and
`used_tokens` measure the checkpoint text, excluding the JSON envelope and
reference metadata. For `recall` and `stats`, `verbosity: "verbose"` includes
result details and operator paths; use it for diagnosis rather than routine
retrieval.

### Lifecycle instructions

Hooks inject recalled facts (SessionStart prime). They are historical data, not
tool policy. Do not put a playbook in the prime envelope.

| Layer | When it applies | What it teaches |
|-------|-----------------|-----------------|
| MCP `instructions` + tool descriptions | Every connected host | How to call remember / recall / correct / forget / stats |
| SessionStart prime (Claude Code plugin, or `wire-hooks`) | On with the plugin; opt-in elsewhere | Recalled person + project context |
| `wax-mcp` skill | Install / doctor / rewire only | Host setup. Do not load at session start |
| Project rules (`CLAUDE.md` / `AGENTS.md`) | Pointer only | Follow live MCP server instructions |

You usually only need the Claude one-command, or the HTTP + host snippet in [wax-mcp-hosts.md](wax-mcp-hosts.md). Do not paste a second daily loop.

### Skill: agent operator vs Swift framework

| Skill | Path | Audience |
|-------|------|----------|
| `wax-mcp` | `Resources/skills/public/wax-mcp` | Agents *using* MCP memory tools |
| `wax` | `Resources/skills/public/wax` | Developers writing Swift Wax code |

```bash
# Operator skill (MCP tools): the Claude Code plugin ships it as /wax:wax-mcp.
# Without the plugin, copy it into Claude Code's skills directory:
mkdir -p ~/.claude/skills
cp -R ~/.local/share/waxmcp/skills/wax-mcp ~/.claude/skills/

# Swift framework skill (optional, separate): copy Resources/skills/public/wax
# from a checkout into ~/.claude/skills/wax
```

The published `waxmcp` npm package also ships `skills/wax-mcp` so installs do not require cloning this monorepo.

## Recommended project rules

Do not invent a third playbook. Copy the fences from
[`Resources/skills/public/wax-mcp/references/project-rules.md`](../skills/public/wax-mcp/references/project-rules.md):

- **AGENTS.md / CLAUDE.md / Cursor rules** — pointer to live MCP server instructions
- **OpenClaw `SOUL.md`** — short Memory section; append, do not replace the soul
- **Native Hermes** — do not paste the MCP `session_open` loop. `memory.provider: wax-memory` owns lifecycle; call `wax_remember` / `wax_recall`. Omit `mode` unless you need an override.

The README [Agent Quick Start](../../README.md#agent-quick-start) shows both as copy-paste `<details>`.

## Run doctor

```bash
npx -y waxmcp@latest doctor
# or from a local build:
swift run --traits MCPServer wax-cli mcp doctor
# staged CLI after `waxmcp install`:
# ~/.local/share/waxmcp/runtime/darwin-arm64/wax-cli mcp doctor
```

`doctor` is host-name agnostic. It smoke-checks the daily tool surface
(`remember`, `recall`, `stats`). Set `WAX_MCP_TOOLS=legacy` to check the
previous eight-tool catalog.

Shared HTTP (LaunchAgent or the persistent launcher) is a different check:

```bash
npx -y waxmcp@latest vector-health
```

Green only when both `vectorSearchEnabled` and `queryEmbeddingAvailable`
are true. After `waxmcp install`, restart HTTP if it is already a service —
do not start a second writer:

```bash
launchctl kickstart -k "gui/$(id -u)/ai.wax.mcp-http"
# or, if that LaunchAgent is not loaded:
# ~/.local/share/waxmcp/bin/start-wax-mcp-http.sh
```

Native Hermes (see [wax-mcp-hosts.md](wax-mcp-hosts.md)):
`memory.provider: wax-memory` only. Never `plugins.enabled`. After
`install-hermes-plugin` from this tree:

```bash
hermes wax-memory doctor
hermes plugins doctor wax-memory
```

Those two commands are the operator path. `hermes wax-memory` registers
`status`, `doctor`, and `config` only. A stale plugin copy fails discovery
or import until you reinstall it — do not add `wax-memory` to
`plugins.enabled` to make the subcommand appear.

## Manual serve

```bash
swift run --traits MCPServer wax-cli mcp serve
```

## Memory viewer

The HTTP transport serves a local page for browsing and pruning durable memory:

```bash
npx waxmcp --transport http        # or the LaunchAgent / start-wax-mcp-http.sh
open http://127.0.0.1:3000/viewer
```

It lists every active durable memory newest first, with the host that wrote
it (`wax.host`, when the writer stamped one), project, kind, branch and age.
Search filters by memory text; the menus filter by project, kind and host.
**Forget** retires a memory through the same `forget` path agents use, so
every agent sharing the store stops recalling it, and locked memories stay
protected.

The viewer uses the same broker as the MCP endpoint, so a stdio `wax-mcp`
and an HTTP one on the same store see the same memories. It keeps the HTTP
endpoint's rules: loopback Host/Origin only, and when `--http-auth-token`
(or `WAX_MCP_HTTP_AUTH_TOKEN`) is set the page asks for the token before it
loads any memory. Pass `--no-http-viewer` to turn it off.

## The same memory from the command line

`wax-cli` has the same four verbs as the MCP server, on the same store. Every
memory has a `memory_id`; `correct` and `forget` take the one that `remember`,
`recall` or `search` printed.

```bash
wax-cli remember "The API listens on port 8080"          # {"status": "ok", "memory_id": "durable:0", ...}
wax-cli recall "API port" --limit 3                      # {"count": 1, "items": [{"memory_id": "durable:0", "text": "...", ...}], ...}
wax-cli correct durable:0 "The API listens on port 9090" # {"memory_id": "durable:4", "superseded": "durable:0", ...}
wax-cli forget durable:4                                 # {"forgotten": true, "memory_id": "durable:4", ...}
```

- Output is JSON; `--format text` prints lines for people. `items` is best match first.
- A write is searchable as soon as the command returns. There is no need for `flush`.
- `remember` saves to the project of the current directory and `recall` searches it.
  Both take `--project`, `--repo` and `--cwd`; `recall --scope global` searches every project.
- `correct` keeps the memory's type, project and files, and gives it a new `memory_id`.
- `correct` and `forget` go through the broker, so they don't work with `--direct-store`.

An app that uses the Swift API sees the same memories under a `MemoryID` (a UUID).
`correct`, `forget`, `memory-get`, and `recall` with `ids` over MCP accept that UUID
in place of a `memory_id`, and `wax-cli memory-get` returns it as `portable_id`.

## Feature flags

- `WAX_MCP_TOOLS=daily` (default): `tools/list` is `remember`, `recall`, `correct`, `forget`, `stats`
- `WAX_MCP_TOOLS=legacy`: previous eight-tool catalog (`session_open` … `session_resume`)
- `WAX_MCP_TOOLS=full`: list aliases, graph, and admin tools
- `WAX_MCP_AUTO_SESSION=0`: restore explicit-open (no transport auto-session)
- `WAX_MCP_FEATURE_STRUCTURED_MEMORY=1` (default): enable graph/entity/fact tools
- `WAX_MCP_FEATURE_STRUCTURED_MEMORY=0`: disable structured memory graph tools
- `WAX_MCP_FEATURE_ACCESS_STATS=1` (default): enable access-stat recording + retrieval scoring
- `WAX_MCP_FEATURE_ACCESS_STATS=0`: disable access-stat-based scoring persistence

## MCP tool highlights

- Default coding loop: `remember`, `recall`, `correct`, `forget`, `stats`. The server auto-opens one transport-scoped session. Do not invent a `session_id`. Do not start with `handoff_latest` then `session_start`.
- Daily `tools/list`: `remember`, `recall`, `correct`, `forget`, `stats`. Set `WAX_MCP_TOOLS=legacy` for `session_open`, `session_close`, `memory_get`, `compact_context`, `session_resume`. Set `WAX_MCP_TOOLS=full` for aliases, graph, and admin tools.
- Recall is self-contained. Omitted `scope` is current-project after project/repo resolution. Empty project recall is a miss — pass `scope=global` only when you intend the whole local store (person facts). Global is not an authorization boundary. Supplying both `project` and `repo` requires both exact tags.
- To change a memory, call `correct` with its id and the full new text: it keeps the type, project and files. `remember` with `supersedes` still works.
- Daily schemas list only everyday arguments. The others (`mode`, `filters`, `session_id`, `metadata`, `verbosity`, …) still work, and `WAX_MCP_TOOLS=full` lists them.
- Hit counts are `limit` on every search tool; `topK` remains as an older name.
- Session scoping on reads: `recall` accepts `session_id` (merges that session with durable memory under project scope)
- Writes: `remember` — `memory_type` selects the horizon; durable types stay durable even if `session_id` is present; pass `cwd` when roots are not advertised
- Close: transport teardown checkpoints; do not close on Stop, idle, or compaction; do not call `memory_promote` in the agent loop
- Cross-session retrieval (full catalog): `corpus_search`
- Structured memory graph (full catalog): `entity_upsert`, `fact_assert`, `fact_retract`, `facts_query`, `entity_resolve`
- Native Hermes uses `wax_remember` / `wax_recall` / `wax_stats` and does not take a model-visible Wax UUID.

## npx launcher

The npm launcher is at `Resources/npm/waxmcp` (package name `waxmcp`).

```bash
npx -y waxmcp@latest mcp serve
```

This package includes Apple Silicon binaries under `dist/darwin-arm64/` and
the operator skill at `skills/wax-mcp/`. `waxmcp install` stages both binaries,
the skill, the Hermes provider, a version manifest, and
`bin/start-wax-mcp-http.sh` under `~/.local/share/waxmcp`. It does not write
the `ai.wax.mcp-http` LaunchAgent; see [wax-mcp-hosts.md](wax-mcp-hosts.md).

For users of the published package, no local Wax build is required.
Stage binaries with `npx -y waxmcp@latest install`, then either
the Claude Code plugin (`claude plugin install wax@wax-plugins`) or `swift run --traits MCPServer wax-cli mcp install --scope user` (Claude stdio)
or the shared HTTP path in [wax-mcp-hosts.md](wax-mcp-hosts.md).
Steady-state sessions should call the staged `wax-mcp` binary, not raw `npx`.

For local development:

```bash
export WAX_CLI_BIN=/path/to/Wax/.build/debug/wax-cli
npx --yes ./Resources/npm/waxmcp doctor
```
