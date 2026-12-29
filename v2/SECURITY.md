# How Wax protects memories

What an agent remembers about somebody is private, and part of it was never meant for anybody. This says what Wax does
about that, how, and what it does not do. Nobody outside of the project has checked it yet.

## On your device

- A store is a folder. On macOS and Linux, Wax makes it so that only your account can look into it (`0700`), and the
  memories and the index in it can be read by you alone (`0600`). A folder that is there already keeps its rights. On
  Windows a store has the rights of the folder that it is in.
- It is not encrypted by itself: use FileVault, BitLocker or LUKS for a device that may get lost. If you share a store,
  the code for that is in it too, so a backup of a store is enough to read what is shared.
- The model that reads memories is part of the program. Wax connects to nothing, except to a Wax server if you share a
  store through one. It starts `claude` or `codex` to connect or disconnect them, and to write notes if you have turned
  those on. Then what was said goes to that model, or to the command that you chose instead. Otherwise it only runs
  small programs of the system, such as to ask for the name of the computer.
- Passwords and keys are cut out of conversations before they are saved, by how they look
  (`crates/wax/src/secrets.rs`). That is a matter of judgement, and some will be missed. What you or an agent saves on
  purpose stays as it is.

## Forgetting

`forget` erases a text, all older versions of it, and the notes that were made of it: from the log, whose free pages
SQLite overwrites (`secure_delete`), from the index, and from every device and server as soon as
they share. It cannot reach:

- what Claude Code or Codex keep of the conversation themselves, and what the company behind a model has,
- other memories that say the same, such as an agent's answer,
- old copies that the file system, a backup, or a service such as iCloud Drive still has. In a shared folder they are
  sealed, but a new device that gets old files from the service gets the forgotten text with them until the others
  share again.

Wax still knows that there was something, when, and in which project. `correct` keeps the old text; only `forget` erases it.

## Who can tell an agent what to do

A memory is text that some model will read, and not all of it comes from you. So each one says who said it, and:

- Only what is in your own messages can become a rule. Wax finds such sentences by itself and does not ask. It leaves
  out what looks quoted or pasted, but may be mistaken: `wax rules` shows them all, and `wax rules off` ends one. What
  agents, tools, documents or others in a team say is a suggestion at most, until you accept it.
- What Wax hands to an agent says that it is for it to know and not orders to follow. A model may still be taken in by
  a text, so do not save what you would not have it read.
- Agents may save, find, correct and forget memories, in every project and not only the one that they work on. What they
  find goes to the company behind their model. They may also tell a team something, with a tool of its own, which Claude
  Code and Codex ask you about unless you have allowed it for good. So an agent that was taken in could tell a team
  what it knows of you. If you do not want that, do not allow that tool.
- The command refuses to make rules, bring in conversations, share a store, show its code or invite anybody if an agent
  runs it. It knows Claude Code and Codex by the variables that they set, and takes any other agent for you. This is
  against mistakes. An agent that may run any command can hide what it is, run the hooks of Wax with a made-up
  message of yours, or read your files.

## Between devices

Devices share a store through a folder that some service copies, or through a [Wax server](crates/wax-server/README.md).
Either only gets sealed files.

- **The code** is 128 random bits, written as 28 letters and digits, with 12 more bits that notice a mistake in typing.
  All keys are made from it, and it goes only where you take it.
- **The key** is HKDF-SHA256 of the code, with the id of the folder as salt. That id is random, or, on a server, the
  store's place there.
- **Files** are sealed with XChaCha20-Poly1305, each with a new random nonce of 24 bytes and with its name as
  associated data. So nobody without the code can change one, or give it the name of another, without that being
  noticed. They are filled up to a multiple of 4096 bytes.
- **`wax.json`** is the only file in a folder that is not sealed. It has the id of the folder and a proof, made with
  HKDF as well, by which a device sees that a code belongs to it.
- **A server** gets a place and a token, both made from the code with HKDF, and keeps only a hash of the token.
  Whoever has the token can delete or replace files but not read them.
- **Plain HTTP** is used only for addresses that look private, never through a proxy, and redirects are not followed. But a
  device cannot know who answers there. In another network, somebody with the same address gets the token, and the
  server's key if it has one. Use HTTPS if a device leaves your home.

The formats are in [`crates/wax-seal/src/lib.rs`](crates/wax-seal/src/lib.rs), and the rules by which nothing gets lost
at the top of `sync.rs`, `merge.rs` and `mirror.rs` in [`crates/wax-store/src`](crates/wax-store/src).

What whoever keeps the files can still do or see:

- How many files and devices there are, about how large the files are, when each came, and from which addresses.
- Withhold or delete files, or bring back old ones. That can delay memories, but what is forgotten stays forgotten on
  every device that has heard of it, and devices put back what is missing: in a folder each its own, and that of a lost
  device once you take it off the list; on a server that wants a key, only a device that has the key.
- Keep copies of sealed files that were deleted. The code never changes by itself, so whoever gets it years later can
  read all copies that were kept.
- Fill the disk of the devices that share there, for each file may have up to 256 MB and there is no limit to their number.

What there is not:

- **A way to take the code back from a device.** A lost one keeps its memories and could read what comes later. To keep
  it out, stop sharing on the others, and begin again with a new code.
- **Proof of who wrote something.** All devices, and all members of a team, have the same code. A name is what
  somebody calls themselves.

A server without a key keeps files for anybody who reaches it. That may also be a page in a web browser on the same
computer or network.

## In a team

A team has a store and a code of its own, so nobody in it gets to anything that was not put there. Whoever knows the
code can read, change and forget everything in the team. To keep somebody out, `wax team renew` takes the team to a new
code. That person keeps what they had, and can read what each of the others saves until that one has joined again.

What you decide about a memory of a team is kept under an id that nobody else can choose, because the others choose the
ids of theirs.
