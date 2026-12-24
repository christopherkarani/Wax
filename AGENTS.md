# Wax Agent Instructions

## Public Repository Hygiene

This repository is the public, front-facing Wax source tree. Keep it limited to
source code, tests, release automation, product documentation, examples, and
public integration assets.

Do not commit or track:

- planning scratchpads, execution ledgers, remediation checklists, or task logs
- agent lessons, session notes, handoff notes, or private workflow rules
- marketing drafts for articles, social posts, launch copy, or prompt ideation
- screenshots, issue snapshots, browser captures, or temporary debugging images
- loose root-level analysis reports that are not part of the official docs
- customer, investor, pricing, launch, or unreleased product planning material
- `.grok/`, `.ryk/`, `.skynex/`, `.pi/`, `.opencode/`, agent config dirs
- `spec/`, `CONTEXT.md`, `AUDIT_REPORT.md`, internal reliability/execution plans
- `Resources/npm/waxmcp/dist/`, `*.tgz`, `website/node_modules/`, `__pycache__/`, `*.pyc`
- draft marketing banners (`wax-banner-*.png`, `wax-github-*.png`); keep the shipping `wax-banner.png`

Use external/private notes for working plans. If a public plan is genuinely part
of the product documentation, place it under an official docs surface and make
sure it is written as user-facing documentation, not as an internal task list.

Before committing, run:

```bash
bash Resources/scripts/quality/public_repo_hygiene.sh
```

The command should exit 0. CI runs the same gate on pull requests and `main`.

`Agents.md` and `AGENTS.md` are the same file on this volume (case-insensitive).
Edit one path.

## Change Discipline

- Keep changes scoped to the user request.
- Preserve unrelated local work and generated artifacts.
- Prefer tests or concrete verification for source changes.
- Do not stage build output, caches, screenshots, or local tool directories.

## Navigation

- Text memory facade: `Sources/Wax/Memory.swift`. Photo/video public facades: `Sources/Wax/PhotoRAG/PhotoMemory.swift`, `Sources/Wax/VideoRAG/VideoMemory.swift`.
- Public re-exports live only in `Sources/Wax/PublicAliases.swift`. Do not restore `@_exported import`.
- Package-only engines — do not generate app or docs samples against them: `MemoryOrchestrator`, `PhotoRAGOrchestrator`, `VideoRAGOrchestrator`, `WaxSession`, the `Wax` actor, `MiniLMEmbedder`. Use `Memory` / `PhotoMemory` / `VideoMemory` and `BuiltInEmbeddings.make`.
- Swift public surface source of truth: `Resources/skills/public/wax/references/public-api.md`. If `constraints.md` or the wax skill disagree, follow `public-api.md` and the Swift `public` types.
- Agent broker (one process owns the store and serves it to agents): `Sources/WaxBroker`. Only `wax-mcp` and `wax-cli` depend on it; nothing in `Wax` may.
- Hermes native provider (canonical): `Resources/hermes/wax-memory-plugin`. npm ship copy: `Resources/npm/waxmcp/plugins/hermes`. Listed runtime files must stay byte-identical.
- Operator MCP playbook (using Wax, not changing it): `Claude.md` and `Resources/skills/public/wax-mcp`. Swift/framework work: `Resources/skills/public/wax`.
- Product examples are allowed once reviewed. Until `Examples/` is committed, public paste contract is README + `public-api.md` + `DocsPasteHarnessTests`.

## Public API

- `import Wax` apps use `Memory`, experimental `PhotoMemory` / `VideoMemory`, and the aliases in `PublicAliases.swift`.
- Embedder selection is `Memory.Config.embedding` (`.automatic` / `.builtIn` / `.custom`). Hybrid search degrades to text; `vectorOnly` throws. Check `RAGContext.diagnostics` / `stats()`.
- `Sources/WaxUI` holds SwiftUI screens for apps (product `WaxUI`). Keep their logic in models that build and test on Linux.
- Facts, corrections, users and forgetting are public on `Memory` (`Sources/Wax/Memory+Entries.swift`). Their frames and records are a format other devices read (`EntryMetadata`): add keys, never change one. The MCP entity/fact graph stays MCP/broker-facing, not a public Swift API.
- New public names need a `public-api.md` entry plus the docs/paste tests (`WaxPublicDocsTests`, `DocsPasteHarnessTests`, `VectorSearchDocsTests`).

## Toolchain and Verification

- Swift 6.2+ (`swift-tools-version: 6.2`; `@concurrent` needs it). Package traits. Default traits: `E5Embeddings`, `MiniLMReranker`. Opt-in: `MiniLMEmbeddings` (87 MB; `MCPServer` and `WaxRepo` turn it on, and tests behind `#if MiniLMEmbeddings` need `--traits default,MiniLMEmbeddings`), `ArcticEmbeddings`, `MCPServer`, `WaxRepo`. Linux CI uses Swift 6.2.4. `--traits MCPServer` needs Swift 6.2.3 (Xcode 26.2) or later: that is the MCP Swift SDK's tools version. Builds without the trait never fetch that SDK.
- Day-to-day: `swift test --filter <TestTargetOrCase>`. MCP process tests require `--traits MCPServer`. MiniLM/Arctic/e5 suites stay skipped unless `WAX_TEST_MINILM=1` / `WAX_TEST_ARCTIC=1` / `WAX_TEST_E5=1`.
- Do not start with unfiltered `swift test` — it pulls benches. PR gate: `bash Resources/scripts/quality/production_readiness_gates.sh full` (skips soak/burn benches). CI also runs `opt-in-configs` (MiniLM inference + `--traits WaxRepo`); Arctic stays opt-in. `soak-smoke`, `burn-smoke`, `race-check` (ThreadSanitizer on WaxCoreTests) and `quarantine` run nightly (`nightly-gates.yml`), not on PRs. Known-flaky tests go in `Resources/scripts/quality/quarantined_tests.txt` (never delete them); the nightly `quarantine` mode still runs them.
- Lint: `swiftlint lint --strict` (version pinned in `quality-gates.yml`, rules in `.swiftlint.yml`). Its size limits sit just above the largest file and function: lower them when you split one, never raise them.
- Tests must not `setenv`/`unsetenv`: `--parallel` runs suites concurrently. Inject an `environment:` dictionary into the code under test (or into a spawned `Process`). Assert ordering/events, not tight wall-clock bounds.
- Linux CI (`.github/workflows/waxcore-linux.yml`) is WaxCore + Wax + `wax-cli`/`wax-mcp` with `default,MCPServer` and `swift test --filter WaxCoreTests`, which must run at least 85% of WaxCore's lines. It is not a full Apple/integration proof. Never add `-DGRDBCUSTOMSQLITE`.
- After Linux workflow edits: `bash Resources/scripts/quality/linux_ci_workflow_tests.sh`. After Hermes plugin edits: `bash Resources/scripts/quality/hermes_plugin_tests.sh`.
- Linux `Package.swift` excludes Darwin-only integration files via `waxIntegrationLinuxExcludes`; keep that list honest (`PackageTraitManifestTests`).
- This package is SwiftPM. Do not start library work in XcodeBuildMCP unless the task is `Examples/WaxHNDemo`.

## Hermes MemoryProvider

- Exclusive backend: `memory.provider: wax-memory`. Do not add `wax-memory` to `plugins.enabled`.
- Current contract: local `is_available()`, background `sync_turn` / `queue_prefetch`, `on_session_switch`, `on_memory_write`, `recall_status`, `backup_paths`. Narrow test: `python3 -m unittest discover -s Resources/hermes/wax-memory-plugin/tests -p 'test_*.py'`.
- Vector search silently becomes text-only if only one of `wax-cli` / `wax-mcp` is built with embedder traits. Build both with the same embedder traits (plus `MCPServer` for the server). A build without `MiniLMEmbeddings` gives a MiniLM store to e5 and re-embeds it.

## Risk Areas

- Dual Hermes trees drift unless `hermes_plugin_tests.sh` is green.
- Public docs that name package-only types fail `DocsPasteHarnessTests` / `WaxPublicDocsTests`.
- Video RAG does not transcribe and does not store media bytes; the host supplies transcripts.
- Photos iCloud-only assets are metadata-only / degraded.
- Broker start timeout default is `WAX_BROKER_START_TIMEOUT_SECS=10`; do not drop it back to 5s (parallel process tests).
- A cancelled or timed-out broker start sends SIGTERM and waits up to 2s before SIGKILL, then up to 5s to reap: up to 7s more on that path. The daemon must exit within the 2s grace (`daemon_sigterm_smoke.sh`).
- Broker hand-off (`BrokerHandoff`): a client whose broker start fails on the store lock may stop the holding broker only when it is outdated (no `ping` identity, older version, binary replaced on disk, or this build on another socket with equal settings). Never let a client stop a newer broker or a current one with other settings: two clients would then take the store from each other in turn. A current same-version holder with other settings or from another install is attached to instead (`AgentBrokerClient.resolvedConfiguration`); an attached broker is never restarted or shut down by the client.
- Daemon graceful shutdown drains admitted requests for at most 1s, but closing the store waits for a command already running under the store's locks, such as a long remember or a migration. That command extends shutdown until it completes; a second SIGTERM/SIGINT forces the exit (`_exit(128 + signal)`).
