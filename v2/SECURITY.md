# How Wax protects memories

What an agent remembers about somebody is private, and part of it was never meant for anybody. This says what Wax does
about that, how, and what it does not do. Nobody outside of the project has checked it yet.

## On your device

- A store is a folder that only your account can read (`0700`, its files `0600`). It is not encrypted by itself: use
  FileVault, BitLocker or LUKS for a device that may get lost.
- The model that reads memories is part of the program. Wax connects to nothing, except to a Wax server if you share a
  store through one. It starts `claude` or `codex` only to connect them when you ask for that, and to write notes if you
  have turned those on.
- Passwords and keys are cut out of conversations before they are saved, by how they look
  (`crates/wax/src/secrets.rs`). That is a matter of judgement, and some will be missed. What you or an agent saves on
  purpose stays as it is.
- Forgetting deletes the text from the log, whose free pages SQLite overwrites (`secure_delete`), from the index, and
  from notes that were made of it. The file system and backups of your computer may still have older copies.

## Who can tell an agent what to do

A memory is text that some model will read, and not all of it comes from you. So each one says who said it, and:

- Only words of yours can become a rule. What agents, tools, documents or others in a team say is a suggestion at most,
  until you accept it.
- Agents may save, find and forget memories. They cannot make rules, share a store, see its code, or invite anybody. The
  command knows an agent by the variables that Claude Code and Codex set, so this protects you from mistakes and
  not from a program that means harm. Such a program can read your files anyway.
- What Wax hands to an agent says that it is for it to know and not orders to follow. A model may still be taken in by
  a text, so do not save what you would not have it read.

## Between devices

Devices share a store through a folder that some service copies, or through a [Wax server](crates/wax-server/README.md).
Either only gets sealed files.

- **The code** is 128 random bits, written as 28 letters and digits, of which 12 bits notice a mistake in typing. All keys
  are made from it, and it goes only where you take it. Every device keeps it in its store.
- **The key** of a folder is HKDF-SHA256 of the code, with the random id of the folder as salt.
- **Files** are sealed with XChaCha20-Poly1305, each with a new random nonce of 24 bytes and with its name as
  associated data. So nobody can change one, or give it the name of another, without that being noticed. They are
  filled up to a multiple of 4096 bytes.
- **`wax.json`** is the only file that is not sealed. It has the id of the folder and a proof, made with HKDF as well, by
  which a device sees that a code belongs to it.
- **A server** gets a place and a token, both made from the code with HKDF, and keeps only a hash of the token.
  Whoever has the token can delete files but not read them. Devices use plain HTTP only within a home network or one
  such as Tailscale, and follow no redirects.

The formats are in [`crates/wax-seal/src/lib.rs`](crates/wax-seal/src/lib.rs), and the rules by which nothing gets lost
at the top of `sync.rs`, `merge.rs` and `mirror.rs` in [`crates/wax-store/src`](crates/wax-store/src).

What whoever keeps the files can still do or see:

- How many files there are, about how large, when they come, and from which addresses.
- Withhold or delete files, or bring back old ones. That can delay memories, but what is forgotten stays forgotten on
  every device that has heard of it, and devices put back what is missing.
- Keep copies of sealed files that were deleted. They can be opened only with the code.

What there is not:

- **A way to take the code back from a device.** A lost one keeps its memories and could read what comes later. To keep
  it out, stop sharing on the others, and begin again with a new code.
- **Proof of who wrote something.** All devices, and all members of a team, have the same code. A name is what
  somebody calls themselves.

## In a team

A team has a store and a code of its own, so nobody in it gets to anything that you did not put there. Whoever knows the
code can read, change and forget everything in the team. To keep somebody out, `wax team renew` takes the team
to a new code; that person keeps what they had until then. What you decide about a memory of a team is kept under an
id that nobody else can choose, because the others choose the ids of theirs.
