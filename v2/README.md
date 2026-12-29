# Wax 2 (in development)

Memory for AI agents: one store, on your device, that finds what was said. Wax 2 is a new
implementation in Rust with thin bindings for each language. Wax 1, in the rest of this repository,
stays the released version until Wax 2 replaces it.

| Crate | What it does |
| --- | --- |
| `wax-model` | Runs the small text model on the CPU, with the same output on every processor |
| `wax-core` | Codes, the index and search, with no files, clock or network |
| `wax-store` | The log in SQLite, and the index files beside it |
| `wax-seal` | Encrypts what several devices share |
| `wax-server` | A small server that devices can share through. It cannot read what it keeps |
| `wax-v1` | Reads the stores of Wax 1 |
| `wax` | Puts them together: remember, recall, correct, forget |
| `wax-ffi` | The same as a C library, with JSON in and JSON out |
| `wax-cli` | The `wax` command, for people, scripts and AI agents |
| `wax-jni` | The same for Kotlin and Java |
| `wax-web` | The same for a page in a web browser, as WebAssembly |

[`swift`](swift), [`python`](python), [`node`](node) and [`kotlin`](kotlin) are the libraries for those
languages, and [`app`](app) is an app for the Mac to try it all with. For iPhone and iPad, begin with
[`swift/build-framework.sh`](swift/build-framework.sh), and for Android with
[`kotlin/android.sh`](kotlin/android.sh). [`web`](web) runs all of it inside a web browser.
[`release`](release) makes the packages of all of these.

[`SECURITY.md`](SECURITY.md) says how memories are protected, on a device and between several, and what is not.

## Build

```sh
cd v2
cargo test --release
```

## Try it

```sh
cargo build --release -p wax-cli
target/release/wax remember "The deploy key is in the blue vault."
target/release/wax recall "where is the key for deploying?"
```

For a question about a whole project, such as "in what order did we build this?", you get a little of everything
instead of only what fits best. Where the question does not sound like that, `--wide` asks for it. And if it names a time,
as in "what did I fix last week?" or "on 4 December", what was said then counts for more.

To give Claude Code or Codex the same memory:

```sh
target/release/wax connect claude-code
target/release/wax connect codex
```

From then on, they save every conversation by themselves and begin each new one with your rules and with
how the last ones about the same project ended, whichever of the two those were with. The agent gets four tools: recall,
remember, correct and forget. This adds hooks to `~/.claude/settings.json` or `~/.codex/hooks.json`
and a server called `wax`, and `wax disconnect` takes them away again. Codex asks you once whether it
may run the hooks, when you next start it. It has to be version 0.148 or later.

A rule is something you asked for from now on, such as "always run the tests first". Wax finds rules in
what you say, by looking for such words in English. It never takes them from what an agent, a tool or a
document says, nor from code and quotes in your own messages. If you paste a text without quotes that
has such a sentence in it, though, that can pass for yours. `wax rules` lists them, `wax rules add`
writes one, and `wax rules off m12` says that something is none. An agent can only suggest a rule, and so
do the preferences that Wax 1 kept. `wax rules suggestions` lists those, and each becomes a rule once you say
so with `wax rules on m12`. An agent that runs `wax` in its terminal is refused that, and what it saves
there counts as its own. That is no protection from a program that wants to deceive you, because it can do
whatever you can do on your computer. An agent gets the rules of the project
it works on and those for every project. Where two disagree, it is told that the newer one counts.

What looks like a password or a key is left out, and so is anything between `<private>` and
`</private>`. Conversations that a program had with them, as with `claude -p` and `codex exec`, are not
saved. Of what an agent says while it works for you, longer reports and its last words are, and of what
it answers to other agents and to messages that come by themselves, only longer reports. What was said
before you connected them is not saved either, but `wax import claude-code` and `wax import codex` bring
it in. If you have a hook of your own that keeps some questions from being sent to Codex, those are saved
all the same.

If you used Wax 1, `wax import wax-1` brings in what it remembers, from any of its versions. What you
had it forget or correct stays behind, and its stores are not changed. You can do it again at any time:
it adds what is new, and forgets what Wax 1 has forgotten since. If Claude Code uses Wax 1,
`wax connect claude-code --replace` takes its hooks, its plugin and its server out of the way.

A question about months of work, such as how something went or in what order, has its answer in more messages
than fit in one reply. A language model can say in a few lines what each long conversation came to:

```sh
target/release/wax notes on      # Claude Code writes notes when a conversation is over, at most 20 a day
target/release/wax notes write   # or have the ten latest that are missing written now
target/release/wax notes off
```

This is off until you turn it on, because whoever writes the notes gets to read what was said. Claude Code does it with
your account, without any tools, and keeps nothing of it on your computer. `--with` takes any other command that
reads a request from standard input and prints the answer, such as one for a model on your own computer. Notes are
marked as such, are never a rule, and stay on this computer. If you forget or correct something, every note that
was made from it is erased with it. What others keep of what they were sent, Wax cannot erase. An agent can neither
turn this on nor choose the command.

To have the same memories on several devices, give Wax a folder that a service such as iCloud Drive,
Dropbox or Syncthing keeps the same on all of them, or the address of a [Wax server](crates/wax-server) that you or
somebody you know runs:

```sh
target/release/wax sync start ~/Dropbox/Wax   # on the first one; it prints a code
target/release/wax sync join ~/Dropbox/Wax    # on each of the others; it asks for the code
```

On a Mac you can leave the folder out, and it is `Wax` in your iCloud Drive. From then on, everything
that keeps a store open shares what is new by itself, and so does the hook after every answer of an agent.
`wax sync` does it at once, and `wax sync status` lists the devices.

The files in the folder are encrypted with a key made from the code, so the service or the server sees only how
many there are, how large they are and when they change. If two devices correct the same memory before they
hear of each other, the later correction counts, and both end up with the same. What you forget on one device is
erased from the folder at once and from every other device the next time it shares, and Wax lists the
devices that have yet to do so. Two things it cannot do: a service may keep old versions of files for a
while (a Wax server does not), which are encrypted too, and a device that is lost keeps its memories and the code. In that case,
stop sharing on the others, delete the folder and start again with a new code.

People who work together can share some of what they remember in a team. It is a store of its own, which goes
through a folder that all of them can open, or through a Wax server, and is encrypted in the same way:

```sh
target/release/wax team new "Garden shop" ~/Dropbox/Garden   # prints an invitation for the others
target/release/wax team join ~/Dropbox/Garden                # each of them; it asks for the invitation
target/release/wax team share "Garden shop" m12              # gives the team one of your memories
target/release/wax team tell "Garden shop" "The van is at the garage until Friday."
```

Nothing of yours is in a team until you put it there. What the team knows is found along with your own memories, by
you and by your agents, with the name of whoever saved it, and `--mine` leaves it out. An agent can tell the team
something if you ask it to, and that is marked as said by an agent. It can neither share your memories, nor invite
anybody, nor correct or forget what the team has. If it forgets a memory of yours for you, the copy that you gave the
team goes too, unless somebody there has changed that. Then only you can do it.

What others in a team want is never a rule for your agents. `wax rules suggestions` lists it, and you decide. If you
forget a memory that you shared, the whole team loses it, also if you forget it on another of your devices, and even if
somebody has changed their copy. Four things to know before you invite somebody:

- Everybody in a team can read, correct and forget all that is in it.
- All members use the same code, so names are only what people call themselves. A member who wants to deceive the
  others can save something under another name.
- `wax team renew` keeps somebody out of what comes next, by going on with a new code. What that person has already
  cannot be taken back, and what each of the others saves can still be seen by that person until they have joined again.
- Those who stay join again with the new invitation and `--anyway`. Whoever was kept out can make an invitation like
  that as well, which leads to a place of their own. So take it only from who renewed the team, and ask if in doubt.

For other agents, `wax mcp` is a server for the Model Context Protocol, over standard input and
output.

The model is made from the copy that Wax 1 ships, and becomes part of the program.
