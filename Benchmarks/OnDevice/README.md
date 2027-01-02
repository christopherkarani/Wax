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
| `spotlight-search` | What Core Spotlight's ranked search (`CSUserQuery`) finds |
| `spotlight-tool` | Nothing at first. The model searches by itself with Apple's `SpotlightSearchTool`, set up as in Apple's sample for the on-device model |
| `wax-1` | What Wax 1 finds, in the order of its `.waxMemory` |
| `wax-2` | The brief that Wax 2 (in development) writes |
| `perfect` | Only the messages that have the answer in them. The most that memory can do for this model |

## The rules

- The same model, instructions, question and budget for all: 300 or 1,000 tokens of memory, counted by the
  model's own `tokenCount`. Answers are greedy, one for each question. `spotlight-tool` decides itself how much it
  reads, so its tokens are reported and not limited.
- Everything but Wax 2, which writes its own text, is shown in one form: the day, who said it, and the text, chosen
  best first and shown in the order of time.
- An answer is right if it matches the patterns in [`data/questions.txt`](data/questions.txt). No model judges. A
  sample of answers is also read without knowing whose they are, to see how often the patterns are wrong.
- The questions, the chats and the scoring were committed before any system was run on them. Everything was tried out
  with the 84 older questions in [`../Data/fm-recall.json`](../Data/fm-recall.json) instead (`--practice`).
- Every question, answer and text that the model saw is published, not only the scores.

**Who made this.** The makers of Wax wrote the questions, with the help of Claude, and know how Wax works. The
questions come from one made-up person and are in English. Add your own system by writing one file, as below, or your
own questions in `data/`.

## Run it

Needs a Mac with macOS 27, Xcode 27 and Apple Intelligence, and Python 3.10 or later. The other chats come from
[LongMemEval](https://github.com/xiaowu0162/LongMemEval) (`longmemeval_s_cleaned.json`), which is not part of this
repository. Only its ShareGPT and UltraChat conversations are used, without those in which people speak of themselves.

```sh
app/build.sh
bench=app/build/OnDeviceBench.app/Contents/MacOS/ondevice-bench
run=runs/10000
python3 memory.py store --out $run --size 10000 --longmemeval longmemeval_s_cleaned.json

for s in recent text-search perfect; do python3 memory.py find --out $run --system $s; done
$bench index --run $run      # then wait until Spotlight has read it
for s in spotlight-search sentence-embeddings; do
  $bench find --run $run --system $s
  python3 memory.py take --out $run --system $s --found $run/found-$s.jsonl
done
swift run -c release --package-path .. wax-ondevice-find $run
python3 memory.py take --out $run --system wax-1 --found $run/found-wax-1.jsonl
python3 memory.py find --out $run --system wax-2 --wax path/to/wax      # branch claude/project-thread-m0jp2f, v2/

$bench answer --run $run --system none
$bench answer --run $run --system spotlight-tool
for s in recent text-search sentence-embeddings spotlight-search wax-1 wax-2 perfect; do
  for budget in 300 1000; do $bench answer --run $run --system $s --budget $budget; done
done
$bench clean
python3 score.py $run
```

To add a system, write `found.jsonl` with one line for each question,
`{"id": "when-01", "found": [{"id": "<message id>", "text": "..."}], "ms": 3.1}`, the best first, and pass it to
`memory.py take`.
