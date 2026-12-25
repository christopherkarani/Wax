#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRIPT="$ROOT_DIR/Resources/scripts/quality/production_readiness_gates.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Keep the gate's per-run log directory inside this test's temp dir.
export GATE_LOG_DIR="$TMP_DIR/gate-logs"

# Load gate functions without invoking the production gate modes.
FUNCTIONS_FILE="$TMP_DIR/production_readiness_gates_functions.sh"
awk '$0 != "main \"$@\"" { print }' "$SCRIPT" >"$FUNCTIONS_FILE"
# shellcheck source=/dev/null
source "$FUNCTIONS_FILE"

assert_accepts_summary() {
  local name="$1"
  local summary="$2"
  local log_file="$TMP_DIR/$name.log"
  printf '%s\n' "$summary" >"$log_file"

  local output
  output="$(assert_full_pass_rate "$log_file")"
  if [[ "$output" != *"PASS_RATE: 100.00%"* ]]; then
    echo "FAIL: expected 100% pass rate for $name, got: $output" >&2
    return 1
  fi
}

assert_rejects_summary() {
  local name="$1"
  local summary="$2"
  local log_file="$TMP_DIR/$name.log"
  printf '%s\n' "$summary" >"$log_file"

  if assert_full_pass_rate "$log_file" >/dev/null 2>&1; then
    echo "FAIL: expected pass-rate rejection for $name" >&2
    return 1
  fi
}

assert_rejects_skip_output() {
  local name="$1"
  local output="$2"
  local log_file="$TMP_DIR/$name.log"
  printf '%s\n' "$output" >"$log_file"

  if assert_no_skips "$log_file" >/dev/null 2>&1; then
    echo "FAIL: expected skipped-test rejection for $name" >&2
    return 1
  fi
}

assert_accepts_summary \
  "swift-testing-singular" \
  "Executed 1 test, with 0 failures"

assert_accepts_summary \
  "swift-testing-plural" \
  "Executed 2 tests, with 0 failures"

assert_rejects_summary \
  "swift-testing-failure" \
  "Executed 2 tests, with 1 failure"

assert_accepts_summary \
  "swift-testing-only-filter" \
  $'Test Suite \'Selected tests\' passed at 2026-09-08 15:17:03.816.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds\n􁁛  Test run with 28 tests passed after 9.859 seconds.'

assert_accepts_summary \
  "swift-testing-only-filter-with-suite-count" \
  $'Test Suite \'Selected tests\' passed at 2026-11-03 11:33:22.900.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds\n􁁛  Test run with 9 tests in 1 suite passed after 108.290 seconds.'

assert_accepts_summary \
  "swift-testing-only-filter-single-test" \
  $'Test Suite \'Selected tests\' passed at 2026-11-03 11:33:22.900.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds\n􁁛  Test run with 1 test in 0 suites passed after 0.005 seconds.'

assert_rejects_summary \
  "swift-testing-zero-tests-with-suite-count" \
  $'Test Suite \'Selected tests\' passed at 2026-11-03 11:33:22.900.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds\n􁁛  Test run with 0 tests in 0 suites passed after 0.007 seconds.'

assert_rejects_summary \
  "swift-testing-zero-tests-passed" \
  $'Test Suite \'Selected tests\' passed at 2026-09-08 15:17:03.816.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds\n􁁛  Test run with 0 tests passed after 0.007 seconds.'

assert_rejects_summary \
  "xctest-wrapper-zero-without-swift-testing" \
  $'Test Suite \'Selected tests\' passed at 2026-09-08 15:17:03.816.\n\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.007) seconds'

# A log with no test summary at all (a filter that matched nothing, or a
# crashed runner) must not count as a pass.
assert_rejects_summary \
  "empty-log" \
  ""

assert_rejects_summary \
  "no-test-summary" \
  $'Building for debugging...\nBuild complete! (1.00s)'

# `swift test --parallel` prints no XCTest summary; a positive Swift Testing
# count still proves the run executed tests.
assert_accepts_summary \
  "parallel-swift-testing-without-xctest-summary" \
  $'Build complete! (1.00s)\n􁁛  Test run with 12 tests in 3 suites passed after 1.000 seconds.'

assert_rejects_summary \
  "parallel-zero-swift-testing-without-xctest-summary" \
  $'Build complete! (1.00s)\n􁁛  Test run with 0 tests in 0 suites passed after 0.001 seconds.'

assert_rejects_skip_output \
  "swift-testing-suite-skipped" \
  "Suite FeatureFlaggedTests skipped: requires local fixture"

assert_rejects_skip_output \
  "swift-testing-test-skipped" \
  "Test testRequiresFixture() skipped: requires local fixture"

assert_accepts_expected_skip() {
  local name="$1"
  local output="$2"
  local log_file="$TMP_DIR/$name.log"
  printf '%s\n' "$output" >"$log_file"

  local captured
  if ! captured="$(assert_no_skips "$log_file")"; then
    echo "FAIL: expected allowlisted skip to pass for $name" >&2
    return 1
  fi
  if [[ "$captured" != *"EXPECTED_SKIPS:"* ]]; then
    echo "FAIL: expected allowlisted skip acknowledgement for $name, got: $captured" >&2
    return 1
  fi
}

assert_accepts_expected_skip \
  "arctic-env-gated" \
  'Suite ArcticEmbedderTests skipped: "Set WAX_TEST_ARCTIC=1 to run Arctic embedder tests"'

assert_accepts_expected_skip \
  "e5-env-gated" \
  'Suite E5EmbedderTests skipped: "Set WAX_TEST_E5=1 to run e5 embedder tests"'

assert_accepts_expected_skip \
  "reranker-env-gated" \
  'Suite MiniLMRerankerInferenceTests skipped: "Set WAX_TEST_RERANKER=1 to run MiniLM reranker inference tests"'

assert_accepts_expected_skip \
  "minilm-env-gated" \
  'Test miniLMEmbedderProducesExpectedDimensions() skipped: "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"'

assert_accepts_expected_skip \
  "minilm-fixture-regen" \
  'Test generateMiniLMBaselineFixture() skipped: "Set WAX_GENERATE_MINILM_FIXTURES=1 to regenerate MiniLM baseline fixtures"'

assert_accepts_expected_skip \
  "waxrepo-trait-gated" \
  'Test waxRepoSearchQueryRunsOneShotAndExits() skipped: "Build with --traits default,WaxRepo on macOS 14+ to run WaxRepo executable smoke tests"'

assert_accepts_expected_skip \
  "mcp-trait-gated" \
  'Test mcpDoctorRecognizesRenamedToolSurface() skipped: "Build with --traits default,MCPServer to run wax-mcp smoke tests"'

assert_accepts_expected_skip \
  "platform-gated-docs" \
  'Test docsPasteFoundationModelsSessionCompilesAndCloses() skipped: "Requires macOS 26.0"'

skip_regex="$(full_gate_skip_regex)"
while IFS= read -r class_name; do
  [[ -n "$class_name" ]] || continue
  if [[ ! "$class_name" =~ $skip_regex ]]; then
    echo "FAIL: full-gate skip regex does not cover XCTest class $class_name" >&2
    echo "regex: $skip_regex" >&2
    exit 1
  fi
done < <(
  grep -R --include='*.swift' -h -E 'final class [A-Za-z0-9_]+(Benchmark|Benchmarks|BenchmarkHarness|StabilityTests): XCTestCase' \
    "$ROOT_DIR/Tests" \
    | sed -E 's/.*final class ([A-Za-z0-9_]+): XCTestCase.*/\1/' \
    | sort -u
)

DEFAULT_TEST_LIST="$TMP_DIR/default-tests.txt"
cat >"$DEFAULT_TEST_LIST" <<'EOF'
waxTests.PackageTraitManifestTests/waxMCPProductEnablesMiniLMCompileDefine()
wax_mcpTests.mcpServerTestsRequireTrait()
EOF

assert_default_mcp_trait_tests_omitted "$DEFAULT_TEST_LIST"

MCP_TEST_LIST_NO_DOCTOR="$TMP_DIR/mcp-tests-no-doctor.txt"
cat >"$MCP_TEST_LIST_NO_DOCTOR" <<'EOF'
waxTests.PackageTraitManifestTests/waxMCPProductEnablesMiniLMCompileDefine()
wax_mcpTests.WaxMCPProcessTests/brokerAutoStartHandlesConcurrentFirstAccess()
wax_mcpTests.toolsListContainsExpectedTools()
EOF

if assert_mcp_trait_tests_listed "$MCP_TEST_LIST_NO_DOCTOR" >/dev/null 2>&1; then
  echo "FAIL: MCPServer inventory must require WaxCLI doctor smoke test IDs" >&2
  exit 1
fi

MCP_TEST_LIST="$TMP_DIR/mcp-tests.txt"
cat >"$MCP_TEST_LIST" <<'EOF'
waxTests.PackageTraitManifestTests/waxMCPProductEnablesMiniLMCompileDefine()
wax_mcpTests.WaxMCPProcessTests/brokerAutoStartHandlesConcurrentFirstAccess()
wax_mcpTests.toolsListContainsExpectedTools()
WaxCLITests.WaxCLIMemoryTests/mcpDoctorIsHostAgnosticAndValidatesDailyToolSurface()
WaxCLITests.WaxCLIMemoryTests/mcpDoctorSmokeChecksIsolatedStoreWhenTargetStoreIsHeld()
EOF

assert_mcp_trait_tests_listed "$MCP_TEST_LIST"

DOCTOR_RUN_LOG="$TMP_DIR/mcp-cli-doctor-run.log"
printf '%s\n' \
  'Test mcpDoctorIsHostAgnosticAndValidatesDailyToolSurface() passed after 1.000 seconds.' \
  'Test mcpDoctorSmokeChecksIsolatedStoreWhenTargetStoreIsHeld() passed after 1.000 seconds.' \
  >"$DOCTOR_RUN_LOG"
assert_mcp_cli_doctor_smokes_ran "$DOCTOR_RUN_LOG" >/dev/null

SKIPPED_DOCTOR_LOG="$TMP_DIR/mcp-cli-doctor-skipped.log"
printf '%s\n' \
  'Test mcpDoctorIsHostAgnosticAndValidatesDailyToolSurface() skipped: "Build with --traits default,MCPServer to run wax-mcp smoke tests"' \
  'Test mcpDoctorSmokeChecksIsolatedStoreWhenTargetStoreIsHeld() passed after 1.000 seconds.' \
  >"$SKIPPED_DOCTOR_LOG"
if assert_mcp_cli_doctor_smokes_ran "$SKIPPED_DOCTOR_LOG" >/dev/null 2>&1; then
  echo "FAIL: expected skipped doctor smoke to fail run-log inventory" >&2
  exit 1
fi

MISSING_DOCTOR_LOG="$TMP_DIR/mcp-cli-doctor-missing.log"
printf '%s\n' \
  'Test mcpDoctorSmokeChecksIsolatedStoreWhenTargetStoreIsHeld() passed after 1.000 seconds.' \
  >"$MISSING_DOCTOR_LOG"
if assert_mcp_cli_doctor_smokes_ran "$MISSING_DOCTOR_LOG" >/dev/null 2>&1; then
  echo "FAIL: expected missing doctor smoke to fail run-log inventory" >&2
  exit 1
fi

OPT_IN_SKIPPED_LOG="$TMP_DIR/opt-in-skipped.log"
printf '%s\n' \
  'Test miniLMEmbedderProducesFiniteVectors() skipped: "Set WAX_TEST_MINILM=1 to run MiniLM inference tests"' \
  >"$OPT_IN_SKIPPED_LOG"
if assert_opt_in_suite_ran "$OPT_IN_SKIPPED_LOG" "Set WAX_TEST_MINILM=1" >/dev/null 2>&1; then
  echo "FAIL: opt-in-configs must reject a skipped MiniLM suite" >&2
  exit 1
fi
if ! grep -F 'opt-in-configs)' "$SCRIPT" >/dev/null; then
  echo "FAIL: gate script must expose the opt-in-configs mode" >&2
  exit 1
fi

# opt-in-configs runs WaxRepo before MiniLM and keeps going after a failed
# step, so one regression cannot hide another; it still fails overall.
OPT_IN_ORDER="$TMP_DIR/opt-in-order.log"
: >"$OPT_IN_ORDER"
run_opt_in_waxrepo() { echo waxrepo >>"$OPT_IN_ORDER"; return 1; }
run_opt_in_minilm() { echo minilm >>"$OPT_IN_ORDER"; }
if run_opt_in_configs >/dev/null 2>&1; then
  echo "FAIL: opt-in-configs must fail when any step fails" >&2
  exit 1
fi
if [[ "$(tr '\n' ' ' <"$OPT_IN_ORDER")" != "waxrepo minilm " ]]; then
  echo "FAIL: opt-in-configs must run MiniLM after a failed WaxRepo step (got: $(tr '\n' ' ' <"$OPT_IN_ORDER"))" >&2
  exit 1
fi
: >"$OPT_IN_ORDER"
run_opt_in_waxrepo() { echo waxrepo >>"$OPT_IN_ORDER"; }
if ! run_opt_in_configs >/dev/null 2>&1; then
  echo "FAIL: opt-in-configs must pass when every step passes" >&2
  exit 1
fi
# The MiniLM footprint test measures process memory: it must be skipped from
# the parallel MiniLM run and run alone, or sibling tests' model loads count
# as growth.
if ! grep -F -- '--skip "WaxIntegrationTests\.${MINILM_FOOTPRINT_TEST}"' "$SCRIPT" >/dev/null; then
  echo "FAIL: parallel MiniLM run must skip the footprint test" >&2
  exit 1
fi
if ! grep -F 'swift test --no-parallel --traits default,MiniLMEmbeddings --filter "WaxIntegrationTests\.${MINILM_FOOTPRINT_TEST}"' "$SCRIPT" >/dev/null; then
  echo "FAIL: MiniLM footprint test must run alone with --no-parallel" >&2
  exit 1
fi
if grep -E '"/tmp/wax-gate-' "$SCRIPT" >/dev/null; then
  echo "FAIL: gate logs must live in the per-run GATE_LOG_DIR, not fixed /tmp paths" >&2
  exit 1
fi
if [[ "$GATE_LOG_DIR" != "$TMP_DIR/gate-logs" || ! -d "$GATE_LOG_DIR" ]]; then
  echo "FAIL: gate script must honor GATE_LOG_DIR and create it" >&2
  exit 1
fi

if grep -F 'swift test --traits MCPServer --disable-automatic-resolution list' "$SCRIPT" >/dev/null; then
  echo "FAIL: MCP trait inventory must allow first-time trait dependency resolution" >&2
  exit 1
fi
if ! grep -F 'swift test --traits MCPServer list' "$SCRIPT" >/dev/null; then
  echo "FAIL: MCP trait inventory command is missing" >&2
  exit 1
fi
if grep -F 'swift test --no-parallel --traits MCPServer --skip' "$SCRIPT" >/dev/null; then
  echo "FAIL: do not re-run the whole package serially under MCPServer" >&2
  exit 1
fi
if ! grep -F 'swift test --parallel --traits MCPServer --filter wax_mcpTests' "$SCRIPT" >/dev/null; then
  echo "FAIL: MCPServer unit tests must run in parallel filtered to wax_mcpTests" >&2
  exit 1
fi
if ! grep -F 'swift test --parallel --traits MCPServer --filter WaxCLIMemoryTests' "$SCRIPT" >/dev/null; then
  echo "FAIL: MCPServer gate must run WaxCLIMemoryTests doctor smokes under --traits MCPServer" >&2
  exit 1
fi
if ! grep -F 'Test run with [1-9][0-9]* tests? (in [0-9]+ suites? )?passed' "$SCRIPT" >/dev/null; then
  echo "FAIL: pass-rate helper must require a positive Swift Testing test count" >&2
  exit 1
fi
if grep -E 'Test run with \[0-9\]\+ tests passed' "$SCRIPT" >/dev/null; then
  echo "FAIL: pass-rate helper must not treat a 0-test Swift Testing run as success" >&2
  exit 1
fi
if ! grep -E 'swift test --no-parallel --traits MCPServer --filter .*WaxMCPProcessTests' "$SCRIPT" >/dev/null; then
  echo "FAIL: MCPServer process tests must run serially under --filter WaxMCPProcessTests" >&2
  exit 1
fi
if grep -E '\| tee "\$log_file"' "$SCRIPT" >/dev/null; then
  echo "FAIL: run_and_capture must not tee full swift output onto stdout (GitHub Actions log pipe stalls)" >&2
  exit 1
fi
if ! grep -Fq 'GATE_CMD_TIMEOUT_SECS:-2700' "$SCRIPT"; then
  echo "FAIL: default gate command timeout must be 2700s (MCPServer unit suite exceeded 1200s while still passing)" >&2
  exit 1
fi
if ! grep -Fq 'script -q -F' "$SCRIPT"; then
  echo "FAIL: run_and_capture must PTY-flush swift output so heartbeats are not stale" >&2
  exit 1
fi

QUALITY_GATES="$ROOT_DIR/.github/workflows/quality-gates.yml"
if ! grep -Fq 'cancel-in-progress: true' "$QUALITY_GATES"; then
  echo "FAIL: quality-gates.yml must cancel superseded in-progress runs" >&2
  exit 1
fi
if [[ -f "$ROOT_DIR/.github/workflows/claude-code-review.yml" ]]; then
  echo "FAIL: claude-code-review.yml must not run on pull requests" >&2
  exit 1
fi

SPAM_CMD="$TMP_DIR/spam-swift.sh"
cat >"$SPAM_CMD" <<'EOF'
#!/bin/bash
echo "/tmp/x.swift:1:2: warning: 'Test' is deprecated: Swift Testing is now included in the Swift 6 toolchain. [#DeprecatedDeclaration]"
echo "Executed 1 test, with 0 failures"
EOF
chmod +x "$SPAM_CMD"
SPAM_LOG="$TMP_DIR/spam-capture.log"
SPAM_STDOUT="$TMP_DIR/spam-stdout.txt"
run_and_capture "$SPAM_LOG" bash "$SPAM_CMD" >"$SPAM_STDOUT"
if ! grep -Fq "DeprecatedDeclaration" "$SPAM_LOG"; then
  echo "FAIL: run_and_capture must keep full command output in the log file" >&2
  exit 1
fi
if grep -Fq "DeprecatedDeclaration" "$SPAM_STDOUT"; then
  echo "FAIL: run_and_capture must not stream swift-testing deprecation warnings to stdout" >&2
  exit 1
fi
if ! grep -Fq "GATE_CMD:" "$SPAM_STDOUT"; then
  echo "FAIL: run_and_capture must print a short command breadcrumb on stdout" >&2
  exit 1
fi

TIMEOUT_LOG="$TMP_DIR/timeout-capture.log"
TIMEOUT_STDOUT="$TMP_DIR/timeout-stdout.txt"
set +e
GATE_CMD_TIMEOUT_SECS=2 run_and_capture "$TIMEOUT_LOG" sleep 20 >"$TIMEOUT_STDOUT"
timeout_status=$?
set -e
if [[ $timeout_status -eq 0 ]]; then
  echo "FAIL: run_and_capture must fail when GATE_CMD_TIMEOUT_SECS elapses" >&2
  exit 1
fi
if ! grep -Fq "GATE_TIMEOUT" "$TIMEOUT_STDOUT"; then
  echo "FAIL: run_and_capture must print GATE_TIMEOUT on stdout or the captured stream" >&2
  if ! grep -Fq "GATE_TIMEOUT" "$TIMEOUT_LOG"; then
    echo "FAIL: GATE_TIMEOUT missing from stdout and log" >&2
    cat "$TIMEOUT_STDOUT" >&2
    exit 1
  fi
fi

CAPTURED_COMMANDS="$TMP_DIR/captured-gate-commands.txt"
STUB_LOG_CONTENT="Executed 1 test, with 0 failures"

run_and_capture() {
  local log_file="$1"
  shift
  printf '%s\n' "$*" >>"$CAPTURED_COMMANDS"
  printf '%s\n' "$STUB_LOG_CONTENT" >"$log_file"
}

# Soak and burn steps must fail when their filtered XCTest run executed nothing.
for smoke in run_soak_smoke run_burn_smoke; do
  : >"$CAPTURED_COMMANDS"
  STUB_LOG_CONTENT="Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds"
  set +e
  (set -e; "$smoke") >/dev/null 2>&1
  smoke_status=$?
  set -e
  if [[ $smoke_status -eq 0 ]]; then
    echo "FAIL: $smoke must fail when its filtered XCTest run executed zero tests" >&2
    exit 1
  fi
  STUB_LOG_CONTENT="Executed 1 test, with 0 failures"
  if ! (set -e; "$smoke") >/dev/null 2>&1; then
    echo "FAIL: $smoke must pass when every filtered XCTest run executed tests" >&2
    exit 1
  fi
done

assert_no_skips() {
  local _log_file="$1"
}

assert_stability_gate_sets_search_mode() {
  local gate_name="$1"
  local function_name="$2"
  local test_filter="$3"
  local expected_mode="$4"
  local requested_mode="${5:-}"

  : >"$CAPTURED_COMMANDS"
  if [[ -n "$requested_mode" ]]; then
    WAX_STABILITY_SEARCH_MODE="$requested_mode" "$function_name"
  else
    unset WAX_STABILITY_SEARCH_MODE
    "$function_name"
  fi

  local stability_command
  stability_command="$(grep "$test_filter" "$CAPTURED_COMMANDS" || true)"
  if [[ "$stability_command" != *"WAX_STABILITY_SEARCH_MODE=$expected_mode"* ]]; then
    echo "FAIL: $gate_name stability gate did not pass WAX_STABILITY_SEARCH_MODE=$expected_mode" >&2
    echo "Captured: $stability_command" >&2
    return 1
  fi
}

unset WAX_STABILITY_SEARCH_MODE
assert_stability_gate_sets_search_mode \
  "soak-smoke" \
  run_soak_smoke \
  "ProductionReadinessStabilityTests.testSoakSmokeStability" \
  "hybrid"

assert_stability_gate_sets_search_mode \
  "burn-smoke" \
  run_burn_smoke \
  "ProductionReadinessStabilityTests.testBurnSmokeStability" \
  "hybrid"

assert_stability_gate_sets_search_mode \
  "soak-smoke override" \
  run_soak_smoke \
  "ProductionReadinessStabilityTests.testSoakSmokeStability" \
  "vector" \
  "vector"

assert_lists_unfinished_tests() {
  local log_file="$TMP_DIR/unfinished.log"
  printf '%b\n' \
    '\033[1;39m\xe2\x97\x87 Test run started.\033[0m\r' \
    '\xe2\x97\x87 Test finishesFine() started.\r' \
    '\xe2\x97\x87 Test hangsForever() started.' \
    '\xe2\x97\x87 Test parameterized(value:) started.' \
    '\xe2\x9c\x94 Test finishesFine() passed after 0.012 seconds.\r' \
    '\xe2\x9c\x98 Test hangsForever() recorded an issue at A.swift:3:2: passed nothing' \
    '\xe2\x9c\x98 Test parameterized(value:) failed after 1.0 seconds with 1 issue.' \
    '\xe2\x97\x87 Test skippedOne() started.' \
    '\xe2\x9e\x9c Test skippedOne() skipped: "needs a trait"' \
    '\xe2\x97\x87 Test "Display name" started.' \
    '\xe2\x97\x87 Test case passing 1 argument value \xe2\x86\x92 nan to "Display name" started.' \
    '\xe2\x9c\x94 Test "Display name" with 3 test cases passed after 0.5 seconds.' \
    '\xe2\x97\x87 Test oneCase(x:) started.' \
    '\xe2\x9c\x98 Test oneCase(x:) with 1 test case failed after 0.5 seconds with 1 issue.' \
    "Test Case '-[Suite stuckCase]' started." \
    "Test Case '-[Suite doneCase]' started." \
    "Test Case '-[Suite doneCase]' passed (0.100 seconds)." \
    >"$log_file"

  local captured
  captured="$(unfinished_tests "$log_file")"
  local expected
  expected="$(printf '%s\n' 'hangsForever()' '-[Suite stuckCase]')"
  if [[ "$captured" != "$expected" ]]; then
    echo "FAIL: unfinished_tests listed the wrong tests" >&2
    echo "Expected: $expected" >&2
    echo "Captured: $captured" >&2
    return 1
  fi
}

assert_lists_unfinished_tests

# `full` runs one test target per `swift test` invocation: with every target in one
# run, swift-testing starts all of the package's tests at once and a timing-sensitive
# test waits behind every other one on a small runner.
assert_finds_test_targets() {
  local list_log="$TMP_DIR/default-test-list.log"
  printf '%b\n' \
    '[1/3] Compiling Wax Memory.swift' \
    'Build complete! (1.20s)' \
    'warning: Wax.Memory is deprecated' \
    'WaxCoreTests.AdversarialCoreTests/asyncTimeoutFiresWhenOperationHangs()' \
    'WaxCoreTests.CrashSafetyHarnessTests/testCrashSafetyHarnessScenarios' \
    '\033[0mwaxTests.sessionTrafficProbe()\r' \
    'WaxIntegrationTests.UnifiedSearchTests/pendingPreview()' \
    'waxTests.BrokerAdmissionTests/textRoutes()' \
    'wax_mcpTests.toolsListContainsExpectedTools()' \
    >"$list_log"

  local captured expected
  captured="$(full_gate_test_targets "$list_log" | tr '\n' ' ')"
  expected="WaxCoreTests waxTests WaxIntegrationTests wax_mcpTests "
  if [[ "$captured" != "$expected" ]]; then
    echo "FAIL: full_gate_test_targets found the wrong targets" >&2
    echo "Expected: $expected" >&2
    echo "Captured: $captured" >&2
    return 1
  fi
}

assert_runs_one_target_per_shard() {
  local list_log="$TMP_DIR/shard-test-list.log"
  printf '%s\n' 'WaxCoreTests.a()' 'waxTests.b()' 'WaxCLITests.c()' >"$list_log"

  # The real run_and_capture runs `script`, which reads stdin: a shard loop fed
  # through stdin would hand the remaining target names to the first shard. The
  # calls below give run_full_shards an empty stdin so this stub cannot block.
  run_and_capture() {
    local log_file="$1"
    shift
    printf '%s\n' "$*" >>"$CAPTURED_COMMANDS"
    cat >/dev/null
    : >"$log_file"
  }
  : >"$CAPTURED_COMMANDS"
  assert_full_pass_rate() { :; }
  if ! run_full_shards "$list_log" "(Bench)" </dev/null >/dev/null 2>&1; then
    echo "FAIL: run_full_shards must pass when every shard passes" >&2
    return 1
  fi
  local expected
  expected="$(printf '%s\n' \
    'swift test --parallel --skip-build --filter ^WaxCoreTests\. --skip (Bench)' \
    'swift test --parallel --skip-build --filter ^waxTests\. --skip (Bench)' \
    'swift test --parallel --skip-build --filter ^WaxCLITests\. --skip (Bench)')"
  if [[ "$(cat "$CAPTURED_COMMANDS")" != "$expected" ]]; then
    echo "FAIL: run_full_shards must run each target alone, on the build the list made, with the skip list" >&2
    echo "Expected: $expected" >&2
    echo "Captured: $(cat "$CAPTURED_COMMANDS")" >&2
    return 1
  fi

  # A failing shard does not hide the others' results, and fails the gate.
  : >"$CAPTURED_COMMANDS"
  assert_full_pass_rate() { [[ "$1" != *waxTests* ]]; }
  if run_full_shards "$list_log" "(Bench)" </dev/null >/dev/null 2>&1; then
    echo "FAIL: run_full_shards must fail when a shard fails" >&2
    return 1
  fi
  if [[ "$(wc -l <"$CAPTURED_COMMANDS" | tr -d ' ')" != "3" ]]; then
    echo "FAIL: run_full_shards must run the shards after a failed one" >&2
    cat "$CAPTURED_COMMANDS" >&2
    return 1
  fi

  printf '%s\n' 'Build complete! (1.20s)' >"$list_log"
  if run_full_shards "$list_log" "(Bench)" </dev/null >/dev/null 2>&1; then
    echo "FAIL: run_full_shards must fail when the list names no test target" >&2
    return 1
  fi
}

assert_finds_test_targets
assert_runs_one_target_per_shard
if grep -F 'swift test --parallel --skip "$skip_regex"' "$SCRIPT" >/dev/null; then
  echo "FAIL: full must not run every test target in one swift test invocation" >&2
  exit 1
fi

# Quarantine: the list file parses into target/name/env, feeds the full skip
# list, keeps the footprint test out of opt-in-configs, and the nightly
# quarantine mode runs each entry alone and fails if one fails.
assert_quarantine_contract() {
  local qfile="$TMP_DIR/quarantine.txt"
  printf '%s\n' \
    '# comment line' \
    '' \
    'WaxIntegrationTests.flakyOne WAX_TEST_MINILM=1  # reason' \
    'waxTests.flakyTwo' >"$qfile"
  local saved_file="$QUARANTINE_FILE"
  QUARANTINE_FILE="$qfile"

  if [[ "$(quarantined_tests)" != $'WaxIntegrationTests flakyOne WAX_TEST_MINILM=1\nwaxTests flakyTwo' ]]; then
    echo "FAIL: quarantined_tests must parse target, name and env (got: $(quarantined_tests))" >&2
    return 1
  fi
  if [[ "$(quarantine_skip_suffix)" != "|flakyOne|flakyTwo" ]]; then
    echo "FAIL: quarantine_skip_suffix must list quarantined names (got: $(quarantine_skip_suffix))" >&2
    return 1
  fi
  is_quarantined flakyTwo || { echo "FAIL: is_quarantined must find a listed test" >&2; return 1; }
  if is_quarantined flaky; then
    echo "FAIL: is_quarantined must match whole names only" >&2
    return 1
  fi

  # Own stub: earlier tests redefine run_and_capture to write an empty log.
  run_and_capture() {
    local log_file="$1"
    shift
    printf '%s\n' "$*" >>"$CAPTURED_COMMANDS"
    printf '%s\n' "$STUB_LOG_CONTENT" >"$log_file"
  }
  : >"$CAPTURED_COMMANDS"
  STUB_LOG_CONTENT=$'Test flakyOne() passed after 1.0 seconds.\nTest flakyTwo() passed after 1.0 seconds.'
  if ! run_quarantine >/dev/null 2>&1; then
    echo "FAIL: quarantine mode must pass when every quarantined test passes" >&2
    return 1
  fi
  local expected
  expected="$(printf '%s\n' \
    'env WAX_TEST_MINILM=1 swift test --no-parallel --filter WaxIntegrationTests\.(.+/)?flakyOne\(\)' \
    'env swift test --no-parallel --filter waxTests\.(.+/)?flakyTwo\(\)')"
  if [[ "$(cat "$CAPTURED_COMMANDS")" != "$expected" ]]; then
    echo "FAIL: quarantine mode must run each test alone with its env" >&2
    echo "Expected: $expected" >&2
    echo "Captured: $(cat "$CAPTURED_COMMANDS")" >&2
    return 1
  fi
  STUB_LOG_CONTENT='Test flakyOne() passed after 1.0 seconds.'
  if run_quarantine >/dev/null 2>&1; then
    echo "FAIL: quarantine mode must fail when a quarantined test does not pass" >&2
    return 1
  fi

  printf '%s\n' '# empty' >"$qfile"
  run_quarantine >/dev/null 2>&1 || { echo "FAIL: an empty quarantine list must pass" >&2; return 1; }
  [[ -z "$(quarantine_skip_suffix)" ]] || { echo "FAIL: empty list must add nothing to --skip" >&2; return 1; }

  QUARANTINE_FILE="$saved_file"
  STUB_LOG_CONTENT="Executed 1 test, with 0 failures"
}

assert_quarantine_contract
if ! grep -Fq 'skip_regex="${skip_regex%)}$(quarantine_skip_suffix))"' "$SCRIPT"; then
  echo "FAIL: full must leave quarantined tests out of the PR gate" >&2
  exit 1
fi
if ! grep -Eq '^WaxIntegrationTests\.miniLMEmbedderMemoryStaysFlatUnderConcurrentBatches ' "$ROOT_DIR/Resources/scripts/quality/quarantined_tests.txt"; then
  echo "FAIL: the flaky MiniLM footprint test must stay quarantined until fixed" >&2
  exit 1
fi

# race-check fails on a ThreadSanitizer report even when every test passed.
assert_race_check_contract() {
  : >"$CAPTURED_COMMANDS"
  STUB_LOG_CONTENT='Test run with 3 tests in 1 suite passed after 1.0 seconds.'
  if ! run_race_check >/dev/null 2>&1; then
    echo "FAIL: race-check must pass when the tests pass without a report" >&2
    return 1
  fi
  if ! grep -Fq -- '--sanitize=thread -Xswiftc -DWAX_RACE_CHECK' "$CAPTURED_COMMANDS"; then
    echo "FAIL: race-check must build with ThreadSanitizer and WAX_RACE_CHECK" >&2
    return 1
  fi
  STUB_LOG_CONTENT=$'WARNING: ThreadSanitizer: data race (pid=1)\nTest run with 3 tests in 1 suite passed after 1.0 seconds.'
  if run_race_check >/dev/null 2>&1; then
    echo "FAIL: race-check must fail when ThreadSanitizer reports a race" >&2
    return 1
  fi
  STUB_LOG_CONTENT="Executed 1 test, with 0 failures"
}
assert_race_check_contract

# These run nightly, not on every PR; the nightly workflow also runs the
# quarantine mode.
NIGHTLY="$ROOT_DIR/.github/workflows/nightly-gates.yml"
if grep -Eq 'soak-smoke|burn-smoke|race-check' "$QUALITY_GATES"; then
  echo "FAIL: soak-smoke, burn-smoke and race-check belong in nightly-gates.yml, not the PR gate" >&2
  exit 1
fi
for mode in soak-smoke burn-smoke race-check quarantine; do
  if ! grep -Fq "$mode" "$NIGHTLY"; then
    echo "FAIL: nightly-gates.yml must run $mode" >&2
    exit 1
  fi
done
if ! grep -Fq 'schedule:' "$NIGHTLY"; then
  echo "FAIL: nightly-gates.yml must run on a schedule" >&2
  exit 1
fi
# A self-hosted runner on a public repo must never run fork PR code.
if grep -Fq 'self-hosted' "$QUALITY_GATES" \
   && ! grep -Fq 'github.event.pull_request.head.repo.full_name == github.repository' "$QUALITY_GATES"; then
  echo "FAIL: the self-hosted macOS runner must be limited to same-repo PRs and pushes" >&2
  exit 1
fi

echo "production_readiness_gates_tests: ok"
