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
        shutil.rmtree(trial, ignore_errors=True)
        trial.mkdir(parents=True)
        # The agent works outside any repository, so it can't read this harness or the test.
        with tempfile.TemporaryDirectory(prefix="chatapp-") as scratch:
            workspace = Path(scratch) / "ChatApp"
            shutil.copytree(HERE / "ChatApp", workspace)
            if args.guide:
                skills = ".claude/skills" if args.agent == "claude" else ".agents/skills"
                shutil.copytree(args.guide, workspace / skills / "wax")
            subprocess.run(["git", "init", "-q"], cwd=workspace, check=True)
            record = run_agent(args, prompt, workspace, trial)
            shutil.copytree(workspace, trial / "ChatApp", ignore=shutil.ignore_patterns(".git"))
        record["mentions_wax"] = mentions_wax(trial / "ChatApp")
        write_json(trial / "run.json", record)
        print(f"{trial.name}: agent exit {record['exit']}, {record['seconds']} s", flush=True)


def run_agent(args, prompt: str, workspace: Path, trial: Path) -> dict:
    if args.agent == "claude":
        # Project settings only: the owner's own instructions, plugins and memory must not leak in.
        command = [
            "claude", "-p", prompt, "--output-format", "stream-json", "--verbose",
            "--setting-sources", "project", "--strict-mcp-config",
            "--permission-mode", "acceptEdits",
            "--allowedTools", "Read,Edit,Write,Glob,Grep,Skill,WebFetch,WebSearch",
            "--disallowedTools", "Bash,Task,Agent",
        ]
    else:
        command = [
            "codex", "exec", "--json", "--sandbox", "workspace-write", "--skip-git-repo-check",
            "-c", "mcp_servers={}", "-c", "project_doc_max_bytes=0", "-c", "sandbox_workspace_write.network_access=true",
        ]
    if args.model:
        command += ["--model", args.model]
    if args.agent == "codex":
        command.append(prompt)
    started = time.time()
    with open(trial / "agent.jsonl", "w") as log:
        try:
            exit_code = subprocess.run(
                command, cwd=workspace, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                timeout=args.timeout,
            ).returncode
        except subprocess.TimeoutExpired:
            exit_code = "timeout"
    transcript = (trial / "agent.jsonl").read_text(errors="replace")
    model = re.search(r'"model"\s*:\s*"([^"]+)"', transcript)
    version = subprocess.run([args.agent, "--version"], capture_output=True, text=True).stdout.strip()
    return {
        "agent": args.agent,
        "agent_version": version,
        "model": args.model or (model.group(1) if model else None),
        "prompt": args.prompt,
        "guide": str(args.guide) if args.guide else None,
        "wax_ref": args.wax_ref,
        "exit": exit_code,
        "seconds": round(time.time() - started),
    }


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
                 "-resultBundlePath", str(trial / "test.xcresult")],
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
            ["xcodebuild", *arguments], stdout=output, stderr=subprocess.STDOUT, env=environment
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


def trials(out: Path) -> list:
    return sorted(path.parent for path in out.glob("*/run.json"))


def write_json(path: Path, value: dict) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n")


if __name__ == "__main__":
    main()
