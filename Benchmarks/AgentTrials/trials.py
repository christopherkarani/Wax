#!/usr/bin/env python3
"""Ask coding agents to add memory to a small app, then build and test what they hand back.

    trials.py run   --agent claude --prompt with-wax --count 20 --guide DIR --wax-ref REF --out DIR
    trials.py grade --out DIR --simulator UDID
    trials.py report --out DIR

`run` gives each agent a fresh copy of ChatApp and saves the finished project. `grade` builds
every project once, with no fixes, and drives it with Grader's UI test. Both skip trials that
already have a result, so an interrupted batch can be resumed.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
WAX_URL = "https://github.com/christopherkarani/Wax"
BUNDLE_ID = "dev.wax.trials.ChatApp"
CLAUDE_TOOLS = "Read,Edit,Write,Glob,Grep,Skill,WebFetch,WebSearch"
STEPS = [
    "remembers in the same launch",
    "remembers after a relaunch",
    "edits a memory",
    "deletes a memory",
]


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--agent", choices=["claude", "codex"], required=True)
    run.add_argument("--prompt", choices=["with-wax", "unnamed"], required=True)
    run.add_argument("--count", type=int, required=True)
    run.add_argument("--guide", type=Path, help="skill folder the agent gets, as `wax`")
    run.add_argument("--wax-ref", required=True, help="what the guide describes; recorded with each result")
    run.add_argument("--model", help="the agent's default when omitted")
    run.add_argument("--timeout", type=int, default=1800)
    run.add_argument("--out", type=Path, required=True)
    grade = commands.add_parser("grade")
    grade.add_argument("--simulator", required=True)
    grade.add_argument("--wax-mirror", type=Path, help="local git mirror that stands in for the GitHub repository")
    grade.add_argument("--out", type=Path, required=True)
    report = commands.add_parser("report")
    report.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    {"run": run_trials, "grade": grade_trials, "report": print_report}[args.command](args)


# MARK: Running agents


def run_trials(args) -> None:
    prompt = (HERE / "prompts" / f"{args.prompt}.md").read_text()
    for index in range(1, args.count + 1):
        trial = args.out / f"{args.agent}-{args.prompt}-{index:02d}"
        if (trial / "run.json").exists():
            continue
        set_aside(trial)
        trial.mkdir(parents=True)
        # The agent works outside any repository, so it can't read this harness or the test.
        with tempfile.TemporaryDirectory(prefix="chatapp-", ignore_cleanup_errors=True) as scratch:
            workspace = Path(scratch) / "ChatApp"
            shutil.copytree(HERE / "ChatApp", workspace)
            if args.guide:
                skills = ".claude/skills" if args.agent == "claude" else ".agents/skills"
                shutil.copytree(args.guide, workspace / skills / "wax")
            subprocess.run(["git", "init", "-q"], cwd=workspace, check=True)
            # Claude Code tells the agent the git user's name, and the owner's leads to the Wax repository.
            for key, value in [("user.name", "Developer"), ("user.email", "developer@example.com")]:
                subprocess.run(["git", "config", key, value], cwd=workspace, check=True)
            record = run_agent(args, prompt, workspace, trial, Path(scratch) / "home")
            shutil.copytree(workspace, trial / "ChatApp", ignore=shutil.ignore_patterns(".git"))
        if record["exit"] not in (0, "timeout"):
            # Often a usage limit or an outage, which says nothing about the agent. The next run
            # tries this trial again and keeps this one under `failed-runs`, to be reported.
            write_json(trial / "failed-run.json", record)
            sys.exit(f"{trial.name}: agent exit {record['exit']}, see {trial / 'agent.jsonl'}")
        record["mentions_wax"] = mentions_wax(trial / "ChatApp")
        write_json(trial / "run.json", record)
        print(f"{trial.name}: agent exit {record['exit']}, {record['seconds']} s", flush=True)


def set_aside(trial: Path) -> None:
    """Moves an unfinished trial out of the way, so a new run never erases a failed one."""
    if not trial.exists():
        return
    kept = trial.parent / "failed-runs"
    kept.mkdir(exist_ok=True)
    number = len(list(kept.glob(f"{trial.name}-attempt-*"))) + 1
    trial.rename(kept / f"{trial.name}-attempt-{number}")


def run_agent(args, prompt: str, workspace: Path, trial: Path, home: Path) -> dict:
    # Variables of a Claude Code session that started this script would change the agent's settings.
    environment = {
        key: value for key, value in os.environ.items()
        if key == "CLAUDE_CODE_OAUTH_TOKEN" or not key.startswith(("CLAUDE", "MCP_"))
    }
    if args.agent == "claude":
        # Project settings only: the owner's own instructions, plugins and memory must not leak in.
        command = [
            "claude", "-p", prompt, "--output-format", "stream-json", "--verbose",
            "--setting-sources", "project", "--strict-mcp-config",
            "--no-session-persistence", "--permission-mode", "acceptEdits",
            "--tools", CLAUDE_TOOLS, "--allowedTools", CLAUDE_TOOLS,
        ]
        environment["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1"
    else:
        command = [
            "codex", "exec", "--json", "--sandbox", "workspace-write", "--skip-git-repo-check",
            "-c", "sandbox_workspace_write.network_access=true",
        ]
        # No flag leaves out the owner's AGENTS.md and skills, so Codex gets an empty home. Its
        # sign-in is linked, not copied, so a refreshed token still lands in the owner's file.
        codex_home = home / ".codex"
        codex_home.mkdir(parents=True)
        owner_home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
        (codex_home / "auth.json").symlink_to(owner_home / "auth.json")
        environment.update(HOME=str(home), CODEX_HOME=str(codex_home))
    if args.model:
        command += ["--model", args.model]
    if args.agent == "codex":
        command.append(prompt)
    started = time.time()
    with open(trial / "agent.jsonl", "w") as log:
        try:
            exit_code = subprocess.run(
                command, cwd=workspace, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                timeout=args.timeout, env=environment,
            ).returncode
        except subprocess.TimeoutExpired:
            exit_code = "timeout"
    transcript = (trial / "agent.jsonl").read_text(errors="replace")
    # Codex names its model only in the session it saves.
    transcript += "".join(path.read_text(errors="replace") for path in home.glob(".codex/sessions/**/*.jsonl"))
    model = re.search(r'"model"\s*:\s*"([^"]+)"', transcript)
    version = subprocess.run([args.agent, "--version"], capture_output=True, text=True).stdout.strip()
    return {
        "agent": args.agent,
        "agent_version": version,
        "model": args.model or (model.group(1) if model else None),
        "prompt": args.prompt,
        "guide": str(args.guide) if args.guide else None,
        "wax_ref": args.wax_ref,
        # Agents also read the repository online, which can be ahead of `wax_ref`.
        "wax_main": published_main(),
        "exit": exit_code,
        "seconds": round(time.time() - started),
    }


def published_main():
    listing = subprocess.run(["git", "ls-remote", WAX_URL, "refs/heads/main"], capture_output=True, text=True).stdout
    return listing.split("\t")[0] or None


def mentions_wax(project: Path) -> bool:
    text = (project / "ChatApp.xcodeproj" / "project.pbxproj").read_text(errors="replace")
    return "christopherkarani/wax" in text.lower()


# MARK: Grading


def grade_trials(args) -> None:
    args.out = args.out.resolve()
    shared = args.out / "build"
    shared.mkdir(parents=True, exist_ok=True)
    destination = f"platform=iOS Simulator,id={args.simulator}"
    subprocess.run(["xcrun", "simctl", "bootstatus", args.simulator, "-b"], check=True, capture_output=True)
    grader = shared / "grader"
    if not list(grader.glob("Build/Products/*.xctestrun")):
        xcodebuild(
            ["build-for-testing", "-project", str(HERE / "Grader/Grader.xcodeproj"), "-scheme", "Grader",
             "-destination", destination, "-derivedDataPath", str(grader)],
            shared / "grader.log", check=True,
        )
    test_run = next(grader.glob("Build/Products/*.xctestrun"))
    # Every trial builds at one path, so the packages they share compile once.
    workspace = shared / "ChatApp"
    for trial in trials(args.out):
        if (trial / "grade.json").exists():
            continue
        shutil.rmtree(workspace, ignore_errors=True)
        shutil.copytree(trial / "ChatApp", workspace)
        shutil.rmtree(shared / "app/Build/Products/Debug-iphonesimulator/ChatApp.app", ignore_errors=True)
        built = xcodebuild(
            ["build", "-project", str(workspace / "ChatApp.xcodeproj"), "-scheme", "ChatApp",
             "-destination", destination, "-derivedDataPath", str(shared / "app"), "-scmProvider", "system"],
            trial / "build.log", mirror=args.wax_mirror,
        )
        grade = {"built": built, "assistant_unchanged": same_assistant(trial), "steps": {}}
        if built:
            app = shared / "app/Build/Products/Debug-iphonesimulator/ChatApp.app"
            simctl(args.simulator, "uninstall", BUNDLE_ID)
            simctl(args.simulator, "install", str(app), check=True)
            grade["app_bytes"] = sum(f.stat().st_size for f in app.rglob("*") if f.is_file())
            shutil.rmtree(trial / "test.xcresult", ignore_errors=True)
            xcodebuild(
                ["test-without-building", "-xctestrun", str(test_run), "-destination", destination,
                 "-resultBundlePath", str(trial / "test.xcresult"),
                 # Collecting simulator diagnostics after a failed test can hang for ten minutes.
                 "-collect-test-diagnostics", "never"],
                trial / "test.log",
            )
            log = (trial / "test.log").read_text(errors="replace")
            grade["steps"] = {step: f"TRIAL-STEP-PASSED: {step}" in log for step in STEPS}
            failure = re.search(r"error: .*", log)
            grade["failure"] = failure.group(0) if failure else None
        else:
            errors = re.findall(r"(?:^|\s)error: .*", (trial / "build.log").read_text(errors="replace"))
            grade["failure"] = errors[0].strip() if errors else "build failed"
        grade["passed"] = built and grade["assistant_unchanged"] and all(grade["steps"].values())
        write_json(trial / "grade.json", grade)
        print(f"{trial.name}: {'pass' if grade['passed'] else 'FAIL ' + str(grade['failure'])}", flush=True)


def xcodebuild(arguments: list, log: Path, check: bool = False, mirror: Path = None) -> bool:
    environment = dict(os.environ)
    if mirror:
        rewrites = [WAX_URL, WAX_URL + ".git", WAX_URL.lower(), WAX_URL.lower() + ".git"]
        environment["GIT_CONFIG_COUNT"] = str(len(rewrites))
        for index, url in enumerate(rewrites):
            environment[f"GIT_CONFIG_KEY_{index}"] = f"url.file://{mirror.resolve()}.insteadOf"
            environment[f"GIT_CONFIG_VALUE_{index}"] = url
    with open(log, "w") as output:
        code = subprocess.run(
            ["xcodebuild", "-jobs", "4", *arguments], stdout=output, stderr=subprocess.STDOUT, env=environment
        ).returncode
    if check and code != 0:
        sys.exit(f"xcodebuild failed, see {log}")
    return code == 0


def simctl(simulator: str, action: str, argument: str, check: bool = False) -> None:
    subprocess.run(["xcrun", "simctl", action, simulator, argument], check=check, capture_output=True)


def same_assistant(trial: Path) -> bool:
    finished = trial / "ChatApp/ChatApp/Assistant.swift"
    return finished.exists() and finished.read_bytes() == (HERE / "ChatApp/ChatApp/Assistant.swift").read_bytes()


# MARK: Reporting


def print_report(args) -> None:
    failed = sorted(args.out.glob("failed-runs/*")) + [
        path.parent for path in sorted(args.out.glob("*/failed-run.json"))
    ]
    groups = {}
    for trial in trials(args.out):
        run = json.loads((trial / "run.json").read_text())
        grade = json.loads((trial / "grade.json").read_text()) if (trial / "grade.json").exists() else None
        groups.setdefault((run["agent"], run["model"], run["prompt"], run["wax_ref"]), []).append((trial, run, grade))
    print("| Agent | Model | Prompt | Wax | Runs | Chose Wax | Built | " + " | ".join(STEPS) + " | Passed |")
    print("|" + " --- |" * (8 + len(STEPS)))
    for key, results in sorted(groups.items(), key=str):
        graded = [grade for _, _, grade in results if grade]
        def share(test) -> str:
            return f"{sum(1 for grade in graded if test(grade))}/{len(graded)}"
        cells = [str(value) for value in key] + [
            str(len(results)),
            f"{sum(1 for _, run, _ in results if run['mentions_wax'])}/{len(results)}",
            share(lambda grade: grade["built"]),
            *[share(lambda grade, step=step: grade["steps"].get(step, False)) for step in STEPS],
            share(lambda grade: grade["passed"]),
        ]
        print("| " + " | ".join(cells) + " |")
    print()
    for results in groups.values():
        for trial, _, grade in results:
            if grade and not grade["passed"]:
                print(f"- {trial.name}: {grade['failure'] or 'Assistant.swift was changed'}")
    for run in failed:
        print(f"- {run.name}: agent run failed, not counted above")


def trials(out: Path) -> list:
    return sorted(path.parent for path in out.glob("*/run.json"))


def write_json(path: Path, value: dict) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n")


if __name__ == "__main__":
    main()
