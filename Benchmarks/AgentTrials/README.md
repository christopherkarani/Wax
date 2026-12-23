# Agent trials

Can a coding agent add Wax to an app and get it right the first time? Each trial gives Claude Code or Codex a fresh copy of [ChatApp](ChatApp), a chat app whose assistant forgets everything, and asks for a memory. The agent can read the web but can't build. The harness then builds what it hands back once, with no fixes, and drives the app with a UI test.

A trial passes when the app builds and all four steps work:

1. The assistant uses what the person said earlier in the same launch.
2. It still does after the app is quit and reopened.
3. Editing a memory on the Memories screen replaces the old text, also after a relaunch.
4. Deleting a memory removes it for good.

`prompts/with-wax.md` names Wax and measures whether agents use it correctly. `prompts/unnamed.md` asks for the same feature without naming a library and measures how often agents pick Wax. Agents don't see the test, and run without the owner's own instructions, plugins or MCP servers.

## Run

Needs macOS with Xcode, an iOS 18 or later simulator, and signed-in `claude` and `codex` command line tools. Runs use your own plan.

```bash
OUT=/tmp/wax-agent-trials
./trials.py run --agent claude --prompt with-wax --count 20 --guide ../../Resources/skills/public/wax --wax-ref 0.1.54 --out $OUT
./trials.py run --agent codex  --prompt with-wax --count 20 --guide ../../Resources/skills/public/wax --wax-ref 0.1.54 --out $OUT
./trials.py grade --out $OUT --simulator <UDID>
./trials.py report --out $OUT
```

To test a version that isn't released, make a bare clone with a tag for it and pass it to `grade` as `--wax-mirror`. Each trial keeps the agent's transcript, the finished project, and the build and test logs.
