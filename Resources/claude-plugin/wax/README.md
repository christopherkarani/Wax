# Wax plugin for Claude Code

Local shared memory for Claude Code. One install gives Claude:

- **The Wax MCP server** (`plugin:wax:wax` in `/mcp`) with the daily tools
  `remember`, `recall`, and `stats`. Tool names are
  `mcp__plugin_wax_wax__remember` and so on, for permission rules.
- **Memory hooks**, on by default: a SessionStart prime of recalled person and
  project memory, recall against each prompt, file-tied memory before each `Read`,
  background capture of edits, turns and compactions, and a
  SessionEnd checkpoint.
- **The `wax-mcp` operator skill** (`/wax:wax-mcp`) for install, doctor, and
  rewire work. Daily memory follows the live MCP server instructions, not the
  skill.

Memory lives in one local file, `~/.wax/memory.wax`, shared with Codex,
Cursor, Hermes, and any other host you point at Wax.

## Install

```bash
claude plugin marketplace add christopherkarani/Wax --sparse .claude-plugin Resources/claude-plugin
claude plugin install wax@wax-plugins
```

`--sparse` keeps the checkout to the plugin; the full repository is large.
From inside a session, `/plugin install wax@wax-plugins` works once the
marketplace is added. Update with `claude plugin update wax@wax-plugins`.

## Runtime

The plugin ships no binaries. Its launcher, `scripts/wax-plugin`, picks the
first of these that exists:

1. `WAX_MCP_BIN` / `WAX_CLI_BIN`
2. The runtime this plugin staged in its data directory
   (`~/.claude/plugins/data/wax-wax-plugins/waxmcp`), matching the plugin version
3. The runtime `npx -y waxmcp@latest install` staged in `~/.local/share/waxmcp`
   (or `WAX_MCP_INSTALL_ROOT`)
4. `wax-mcp` and `wax-cli` on `PATH` (Homebrew installs `wax-cli` as `waxmcp`)
5. For the server only: `npx -y waxmcp@<plugin version> mcp serve`

On macOS Apple Silicon with nothing staged, the first session stages the
pinned `waxmcp` runtime into the plugin data directory in the background, so
later sessions start the native binary instead of `npx`. Uninstalling the
plugin removes that copy; your memory file is never touched. Other platforms
need a source build (`swift build --traits MCPServer`) and `WAX_MCP_BIN` /
`WAX_CLI_BIN`, or the binaries on `PATH`.

Check what the launcher resolved:

```bash
~/.claude/plugins/cache/wax-plugins/wax/*/scripts/wax-plugin which
```

## Hooks

Every Wax hook is one line in `hooks/hooks.json`: the launcher's
`hook <role>` subcommand on a Claude Code event. It runs
`wax-cli mcp run-hook --host claude --role <role>` with the hook's JSON on
stdin.

| Event | Role | What it does |
|-------|------|--------------|
| SessionStart (`startup`, `resume`, `clear`, `compact`) | `prime` | Injects recalled memory as session context |
| SessionStart | `ensure-runtime` (async) | Stages the pinned runtime once, if none is found |
| UserPromptSubmit | `prime` | Recalls against the submitted prompt and adds at most 3 lines the session has not seen; silent on a miss (4s budget) |
| PreToolUse (`Read`) | `file-context` | Adds memory tied to the file Claude is about to read (3s budget) |
| PostToolUse (`Edit`, `Write`, `MultiEdit`, `NotebookEdit`, `Bash`), Stop, PostCompact | `capture` (async) | Records edits, finished turns, and compaction summaries without an LLM call |
| SessionEnd | `checkpoint` | Checkpoints the session (5s budget) |

Hooks never block a session. With no `wax-cli` found, a hook exits 0 and
prints nothing. If `wax-cli mcp wire-hooks` already put the same role in your
Claude Code settings, the plugin skips that role so context is not injected
twice; set `WAX_PLUGIN_FORCE_HOOKS=1` to run it anyway.

## Moving from `wax-cli mcp install`

If you registered Wax before, remove the old entries so Claude does not see
two `wax` servers:

```bash
claude mcp remove wax -s user
rm -rf ~/.claude/skills/wax-mcp   # only if you copied the skill there
```

Hooks that `wax-cli mcp wire-hooks` wrote into `~/.claude/settings.json` keep
working; the plugin defers to them. Delete those entries to let the plugin own
the hooks.

## Sharing one server with other hosts

The plugin starts Wax over stdio. Identical Wax servers share one broker
daemon automatically. If you run the shared HTTP server
(`http://127.0.0.1:3000/mcp`) with a different configuration, disable this
plugin's server in `/mcp` and register the URL instead:

```bash
claude mcp add wax -t http -s user -- http://127.0.0.1:3000/mcp
```

## Troubleshooting

- `/plugin` shows load errors on its **Errors** tab.
- `/mcp` shows whether `plugin:wax:wax` connected.
- `claude --debug` logs each hook run.
- `npx -y waxmcp@latest doctor` and `npx -y waxmcp@latest vector-health`
  check the runtime and the store.
- The background runtime staging logs to
  `~/.claude/plugins/data/wax-wax-plugins/ensure-runtime.log`.
