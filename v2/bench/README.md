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
| LoCoMo, 1,535 questions | 82.5% | 88.9% | 94.6% | 9 ms | 5,882 |
| LongMemEval-S, 479 questions | 93.5% | 97.1% | 98.5% | 31 ms | 246,595 |
| BEAM 100K, 355 questions | 65.8% | 72.6% | 78.0% | 13 ms | 5,732 |

The times are from a virtual machine with four cores. A few questions do not say where their answer is,
so they do not count here.

With `--answers MODEL`, Claude also answers each question from the brief alone and then judges the
answers, with the prompts of each benchmark. This uses the `claude` command and your account, for about
3,100 requests with LoCoMo, 1,000 with LongMemEval and 2,500 with BEAM for each size of brief. It says
so and asks first.

The data is not part of this repository. LoCoMo and LongMemEval are downloaded, and for BEAM the command
says what to clone.
