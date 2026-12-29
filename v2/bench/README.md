# Benchmarks

One command runs LoCoMo, LongMemEval-S and BEAM (100K), on Linux and on a Mac. It needs Python 3.10 or
later and nothing else.

```sh
cargo build --release -p wax-cli
python3 bench/run.py locomo
python3 bench/run.py
```

Each message of a conversation is a memory. For each question Wax makes a brief of so many tokens, and
this counts how many of the messages that have the answer in them are in the brief. It fails if that is
more than a point lower than in [expected.json](expected.json).

| Evidence in a brief of | 2,000 tokens | 4,000 | 8,000 | p50 with 4,000 | Messages |
| --- | --- | --- | --- | --- | --- |
| LoCoMo, 1,535 questions | 88.6% | 93.1% | 96.5% | 8 ms | 5,882 |
| LongMemEval-S, 479 questions | 95.2% | 97.9% | 99.3% | 18 ms | 246,595 |
| BEAM 100K, 355 questions | 75.3% | 82.3% | 90.7% | 14 ms | 5,732 |

A message counts if any of it is there, because a brief tells the parts that fit the question and only
begins others. The command also says how much of the text of the evidence was told. With 4,000 tokens
that is 92.9%, 96.7% and 69.1%.

Questions about a whole conversation, such as in what order something came up, get a brief with a little of
everything. For the 75 of those in BEAM, that finds 84% of the evidence in 8,000 tokens instead of 51%, but mostly
the beginnings of messages.

A question may also name a time, such as "in May 2023" or "last week", and then what was said at that time or soon
after counts more. For the 202 questions of LoCoMo that name a month or a year, that finds 94% of the evidence in 2,000
tokens instead of 79%.

LongMemEval says when each question is asked. For the others it is the day after the last of what was said.

The run of LongMemEval is from before both. It has seven questions of the first kind, and some ninety of the second. In a
smaller test with those, more was found for either.

The times are from a virtual machine with four cores. A few questions do not say where their answer is, so
they do not count here.

With `--answers MODEL`, Claude also answers each question from the brief alone and then judges the
answers, with the prompts of each benchmark. This uses the `claude` command and your account, for about
3,100 requests with LoCoMo, 1,000 with LongMemEval and 2,500 with BEAM for each size of brief. It says
so and asks first. With `--notes MODEL`, it first has Claude write notes about the conversations, as `wax notes`
does, which is another 490 requests for BEAM.

A judge may like the answers of its own kind. With `--judge-with COMMAND`, Claude still answers, and any other command
that reads what it is asked and prints its answer is the judge, such as `"ollama run qwen3"`. Both judge the same
answers if you run it once with that and once without, because those that are there are not asked for again.
What each judge says is in a `results` file of its own.

The data is not part of this repository. LoCoMo and LongMemEval are downloaded, and for BEAM the command
says what to clone.

## A million memories

`cargo run --release -p wax --example scale <new folder> 1000000 <store> <questions>` fills a store with the
messages of another one, over and over, with a few bits of their codes changed each time after the first. With
those of LongMemEval that is 7.6 GB, and 1.6 million passages. On the same machine:

| | 246,595 messages | A million |
| --- | --- | --- |
| Search everywhere, p50 and p95 | 9 and 14 ms | 14 and 19 ms |
| The same with reading the question | 17 and 27 ms | 21 and 31 ms |
| Brief from everywhere, with reading the question | | 42 and 56 ms |
| Brief from one of 2,000 projects | | 20 and 31 ms |
| Save | | 0.2 and 1.4 ms |
| Open and first question | | 30 ms |
| Forget one for good | | 0.5 s |

Right after a restart, with nothing of it in memory yet (`echo 3 > /proc/sys/vm/drop_caches`), the first
question takes 0.4 s and the next ones about 0.1 s.
