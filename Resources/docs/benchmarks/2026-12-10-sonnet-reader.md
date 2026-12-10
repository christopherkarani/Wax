# Wax memory benchmarks with a Claude Sonnet 5.5 reader, December 2026

LongMemEval-S and LoCoMo QA rerun at `17b211996` with `claude-sonnet-5-5` as both reader and
judge. The [November report](2026-11-06-memory-benchmarks.md) used `claude-haiku-5-5` as reader.
Retrieval, prompts, judges and scoring are unchanged; only the reader model and the number of
retrieved items passed to it differ. Every row comes from the harness in
[`Benchmarks/`](../../../Benchmarks/README.md).

## Summary

| Benchmark | Wax | Reader context (median tokens) | Same reader, perfect context |
|---|---|---|---|
| LongMemEval-S, 500 questions | **96.9%** (top 10 sessions; runs 97.0 / 97.2 / 96.6); task-averaged 97.3% | 34.2k | Oracle sessions: 99.0% (6.9k) |
| LoCoMo, 1,540 questions, LLM judge J | **92.8%** (top 150 turns; runs 92.9 / 92.5 / 92.9) | 6.4k | Full conversation: 94.1% (25.1k) |

Wax is the default `Memory` path: e5-small-v2 embeddings, hybrid search at the store's default
text weight, MiniLM cross-encoder reranking. Token counts are characters / 4 of the full reader
prompt.

Most of the gap between the November Haiku numbers (89.4% and 73.8%) and these comes from the
reader: with full context, LoCoMo goes from 76.6% with Haiku to 94.1% with Sonnet.

## Retrieval

Unchanged from the November report, measured again at this commit.

| Benchmark | R_all@5 | R_all@10 | Other |
|---|---|---|---|
| LongMemEval-S, session level, `--observed-at`, 419 scored | 0.947 | 0.983 | NDCG@10 0.951 |
| LoCoMo, 1,535 scored | 0.600 | 0.665 | R_all@30 0.747, @60 0.818, @100 0.852 |

## LongMemEval-S QA

Official CoT reader prompt and per-type judge prompts.

| Context | Accuracy | Task-averaged | Median / p90 tokens |
|---|---|---|---|
| Oracle (evidence sessions only) | 99.0% | 98.9% | 6.9k / 11.8k |
| Wax top 10 sessions, mean of 3 | **96.9%** | 97.3% (run 1) | 34.2k / 38.9k |
| Wax top 5 sessions | 93.6% | 93.6% | 17.6k / 20.7k |

Top 10 per type (run 1): single-session user 100%, single-session assistant 96.4%,
preference 96.7%, multi-session 96.7%, temporal 96.9%, knowledge update 97.2%,
abstention 93.3%. Of the 15 misses in run 1, 6 had every evidence session in the top 10.

## LoCoMo QA

Mem0's reader prompt and CORRECT/WRONG judge, categories 1-4.

| Context | J | Multi-hop | Temporal | Open-domain | Single-hop | Median / p90 tokens |
|---|---|---|---|---|---|---|
| Full conversation | 94.1% | 96.5% | 91.9% | 81.3% | 95.6% | 25.1k / 27.8k |
| Wax top 150, mean of 3 | **92.8%** | 93.7% | 91.6% | 80.9% | 94.3% | 6.4k / 7.4k |
| Wax top 60, mean of 3 (90.8 / 91.0 / 91.4) | 91.1% | 90.3% | 91.2% | 78.1% | 92.8% | 2.8k / 3.2k |
| Wax top 30 | 88.1% | 86.2% | 88.8% | 78.1% | 89.5% | 1.5k / 1.8k |

At top 60, 71 of 141 misses (run 1) had every evidence turn in front of the reader. Multi-hop
misses are mostly partial recall: one evidence turn ranks high and another, worded differently
from the question, ranks past 100. Top 150 recovers 16 of the 28 multi-hop misses.

## Experiments that did not ship

- A type-agnostic reader prompt (dedupe before counting, latest session wins, date arithmetic,
  explicit abstention): LongMemEval top 10 96.0% against 96.9%; LoCoMo top 60 91.2% against
  91.1%. Within noise.
- Same-session neighbor turns around each LoCoMo hit (top 30, one neighbor each side): 90.9%,
  no better than top 60 at a larger prompt.
- Pseudo-relevance feedback (search again with the query plus each of the top 3 hits' text,
  weighted reciprocal-rank fusion): LoCoMo multi-hop R_all@60 0.504 to 0.543 and all-question
  R_all@30 0.747 to 0.771; LongMemEval R_all@5 0.947 to 0.952. Search took 4-6x longer, so it
  was not adopted.

## Comparability

Published memory-system scores mostly use other readers and judges (GPT-4o, GPT-4.1, gpt-4o-mini
judges) and rarely state context size, so they are not directly comparable to these rows. The
closest published setup is Supermemory's LongMemEval-S result with a Claude Sonnet 5.5 reader
(94.0%). Machine: Apple M3 Max. 36,800 `claude -p` calls in total, no errors.
