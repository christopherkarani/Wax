# Memory for Apple's on-device model: a benchmark

Apple's on-device model can read only a few thousand tokens at once, and knows nothing about the person who uses it.
An app that wants it to remember has to pick a few hundred tokens out of everything that was ever said. This measures
how well different ways of picking them work.

One made-up person talks to an assistant through 2026: 112 chats, 224 messages. They are mixed with up to 100,000
messages of other, impersonal chats. Then the on-device model gets 200 questions, each in a new session, as of
30 December 2026.

| Kind | Questions | What it takes |
| --- | --- | --- |
| reworded | 40 | One fact, asked for in other words |
| changed | 26 | Something that changed: how it is now, or how it was before |
| when | 26 | A date, often from "yesterday" or "on Saturday" in a dated message |
| combine | 24 | Two messages |
| infer | 26 | Applying a fact: what to order after giving up meat |
| lookalike | 18 | Telling similar people and things apart |
| advice | 14 | What the assistant said, not the person |
| unknown | 26 | Saying "I don't know", because it was never said |

## The systems

| Name | What the model gets |
| --- | --- |
| `none` | Nothing. What can be guessed |
| `recent` | The latest messages that fit |
| `text-search` | SQLite's full-text search (FTS5, BM25) |
| `sentence-embeddings` | Nearest by `NLEmbedding.sentenceEmbedding`, which is part of Apple's systems |
| `spotlight-search` | What Core Spotlight's ranked search (`CSUserQuery`) finds with the whole question, then with each of its words |
| `spotlight-tool` | Nothing at first. The model searches by itself with Apple's `SpotlightSearchTool` |
| `wax-1` | What Wax 1 finds, in the order of its `.waxMemory` |
| `wax-2` | The brief that Wax 2 (in development) writes |
| `perfect` | Only the chats that have the answer in them. The most that memory can do for this model |

## The rules

- The same model, instructions, question and budget for all: 300 or 1,000 tokens of memory, counted by the
  model's own `tokenCount`. Answers are greedy, one for each question. `spotlight-tool` decides itself how much it
  reads, so its tokens are reported and not limited.
- Everything but Wax 2, which writes its own text, is shown in one form: the day, who said it, and the text, chosen
  best first and shown in the order of time.
- An answer is right if it matches the patterns in [`data/questions.txt`](data/questions.txt). No model judges. A
  sample of answers is also read without knowing whose they are, to see how often the patterns are wrong.
- How long an answer takes is measured at the end with 40 of the questions again, when the Mac has nothing else to read.
- The questions, the chats and the scoring were committed before any system was run on them. Everything was tried out
  with the 84 older questions in [`../Data/fm-recall.json`](../Data/fm-recall.json) instead (`--practice`).
- Every question, answer and text that the model saw is published, not only the scores.

## What was tried for Spotlight

All of this was tried with the practice questions only.

- The text of a message goes into its title, display name, description and text content. In our tests the tool gave the
  model only the title, the display name, the date and the author, so with the text elsewhere the model never saw it.
- With the tool's `.complete` guide every question failed, because the guide alone is larger than the model's window.
  `.focused(.items)` in the compact format takes about 135 tokens and is used.
- In our tests an item was found only if it had every word of the search. So `spotlight-search` also searches for each
  word of the question, and lists what the whole question found first, then the rest by how many words found it. The
  tool's instructions ask for one keyword, and for another search with a different word if nothing is found.
- The tool was tried with 5, 10 and 20 results: 45, 46 and 46 of 84 right, which is no real difference. 10 is kept.
- The tool puts its columns in another order each time the app starts, so its answers change a little from run to run:
  44 and 46 right in two runs with the same settings. So it runs three times, and all three are published.
- Another instruction was tried last, when Spotlight also found by meaning (below): a short phrase of two or three
  words in place of one keyword. It had 37 of 84 right, against 45 for one keyword at the same time, which is kept. The
  tool's guide for similar meaning (`.dynamic` with `similarityMatch`) could not be used: the on-device model wrote
  the search into its answer and did not call the tool, and gave no answer in two minutes if it had to call it.

**Finding by meaning takes time.** Spotlight finds the words of a message right after indexing, but finds by meaning
only after another process of macOS has read it. In our first test that had not happened an hour after indexing and had
two hours after; the process had begun after an hour and a half. We don't know what starts it. Once it was running, new
messages could be found by meaning in less than a minute. On the practice questions it changed little: 64 and 60 right
in place of 63 and 58 for `spotlight-search`, and no clear change for `spotlight-tool`, whose searches are for words.

So the benchmark waits for it. Each size has a copy of the app of its own, since an app's searches go through all that
it has indexed. [`data/probes.txt`](data/probes.txt) has 12 made-up messages that are put evenly among the others, only
in Spotlight, and other words for each. Spotlight is ready when the same ones are found by meaning for half an hour,
with some at the beginning, in the middle and at the end, and the processes that read are quiet, but after 24 hours at the latest.
Then they are taken out, and the questions are asked. How long it took is published.

## What was changed after the first answers

The questions, the chats and what counts as right were committed before the first run. Reading the answers for 224
messages showed a mistake, a comparison that was missing, and three patterns
that were too narrow. None of this changes an answer of Wax.

- For six of the questions about advice, `perfect` got the person's message and not the reply that has the answer. It
  was run again with the right one. It now also gets the other side of each chat, because it is meant to be the most
  that memory can do. Its first answers are published too, in `first/`.
- Wax 2 gives the model whole exchanges, and the other systems found single messages. That helped Wax 2 with the
  questions about advice. So each of the others also runs with the other side of whatever it found, as
  `text-search-exchanges` and so on. Anyone who uses such a search can do the same.
- Three patterns were too narrow and refused right answers, which was seen in the answers of `perfect`: "the 28th"
  without a month (when-25), "it is working" (changed-22) and "the repair at Feldmann" (lookalike-14). They count as right
  for every system now.

**Who made this.** The makers of Wax wrote the questions, with the help of Claude, and know how Wax works. The
questions come from one made-up person and are in English. Add your own system by writing one file, as below, or your
own questions in `data/`.

## Run it

Needs a Mac with macOS 27, Xcode 27 and Apple Intelligence, and Python 3.10 or later. The other chats come from
[LongMemEval](https://github.com/xiaowu0162/LongMemEval) (`longmemeval_s_cleaned.json`), which is not part of this
repository. Only its ShareGPT and UltraChat conversations are used, without those in which people speak of themselves.
That is enough for 39,000 messages. The rest of 100,000 comes from the first file of
[UltraChat](https://huggingface.co/datasets/stingning/ultrachat) (`train_0.jsonl`), by the same rule.

```sh
swift build -c release --package-path .. --product wax-ondevice-find
for step in index others spotlight again times; do
  ./run.sh $step runs/10000 10000 path/to/wax longmemeval_s_cleaned.json train_0.jsonl
done
python3 score.py runs/10000
python3 score.py runs/10000/times      # only for the times
```

Wax 2 is on the branch claude/project-thread-m0jp2f, in `v2/`. [`run.sh`](run.sh) says what each step does, and goes on
where it was if it is started again. `ondevice-bench clean` in `app/build/10000` takes everything out of Spotlight.

To add a system, write `found.jsonl` with one line for each question,
`{"id": "when-01", "found": [{"id": "<message id>", "text": "..."}], "ms": 3.1}`, the best first, and pass it to
`memory.py take`.
