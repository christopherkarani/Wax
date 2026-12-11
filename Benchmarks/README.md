# Wax memory benchmarks

Reproducible retrieval, end-to-end QA, and systems benchmarks for Wax. Results and
analysis: [Resources/docs/benchmarks/2026-11-06-memory-benchmarks.md](../Resources/docs/benchmarks/2026-11-06-memory-benchmarks.md);
with a Claude Sonnet 5.5 reader: [2026-12-10-sonnet-reader.md](../Resources/docs/benchmarks/2026-12-10-sonnet-reader.md).

This is a separate SwiftPM package so the benchmark harness never ships with Wax. It
depends on the parent package with the `MiniLMEmbeddings`, `ArcticEmbeddings` and `E5Embeddings` traits.

| Benchmark | What it measures | Protocol source |
|---|---|---|
| LongMemEval-S retrieval | Does Wax find the evidence sessions/turns? | LongMemEval `src/retrieval` (commit 9e0b455f) |
| LongMemEval-S QA | Answer accuracy with Wax as the memory | LongMemEval `src/generation`, `src/evaluation` |
| LoCoMo retrieval + QA | Evidence recall and LLM-judge accuracy (J) | Mem0 `evaluation/` (commit aae5989e) |
| Systems | Ingest rate, disk, cold open, query latency, recall@10 vs exact | MS MARCO passages + all-MiniLM-L6-v2 |

## Layout

```
Sources/WaxBench/main.swift       wax-bench retrieve: fresh store per job, public Memory API only
Sources/WaxBench/Perf.swift       wax-bench perf: ingest / query timing on precomputed vectors
Sources/WaxBench/HTTPEmbeddings.swift  --embedder http://...: embed through scripts/embed_server.py
scripts/longmemeval_prepare.py    LongMemEval JSON -> jobs + gold (official corpus and filter logic)
scripts/longmemeval_score_retrieval.py  official recall_any/recall_all/ndcg_any, turn->session
scripts/longmemeval_baselines.py  bm25 / bm25norm / minilm / contriever / stella reference retrievers
scripts/longmemeval_qa.py         reader prompts (CoT, json history), per-type judge prompts, scoring
scripts/locomo.py                 LoCoMo prepare / recall / reader / judge / score (Mem0 prompts)
scripts/llm_run.py                resumable parallel runner over `claude -p`
scripts/mem0_locomo.py            mem0 (open-source mem0ai) on LoCoMo: ingest, search, reader prompts
scripts/embed_server.py           local HTTP embedder, so Wax and a baseline can share one model
scripts/perf_*.py, perf_run_all.sh  systems benchmark data prep, competitors, driver, summary
```

## Build

```bash
cd Benchmarks
swift build -c release --build-system native   # native: the swiftbuild backend fails on Swift 6.4 here
```

Building a sub-package with traits can rewrite the parent `Package.resolved`; restore it
with `git checkout -- ../Package.resolved` afterwards.

## Data

Downloaded data is untrusted: keep it in its own directory and run Python with `-I`.

```bash
DATA=/path/to/bench-data; mkdir -p $DATA/longmemeval $DATA/locomo
for f in longmemeval_s_cleaned.json longmemeval_oracle.json; do
  curl -L -o $DATA/longmemeval/$f https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/$f
done
curl -L -o $DATA/locomo/locomo10.json https://raw.githubusercontent.com/snap-research/locomo/main/data/locomo10.json
```

## 1. LongMemEval-S retrieval

```bash
RUNS=/path/to/runs; S=Benchmarks/scripts; BIN=Benchmarks/.build/release/wax-bench
for g in session turn; do
  python3 -I $S/longmemeval_prepare.py --input $DATA/longmemeval/longmemeval_s_cleaned.json \
    --granularity $g --jobs $RUNS/lme_s_$g.jobs.jsonl --gold $RUNS/lme_s_$g.gold.jsonl
done
# Wax: --mode text | vector | hybrid | hybrid:<alpha>, --embedder minilm | arctic | e5
# No --mode: hybrid with the store's default text weight (0.4 for e5, 0.5 otherwise), as Memory
# searches by default; --mode hybrid is exactly 0.5.
$BIN retrieve --input $RUNS/lme_s_session.jobs.jsonl --output $RUNS/wax-vector-minilm-session.ranked.jsonl \
  --mode vector --embedder minilm --top-k 300 --concurrency 4
python3 -I $S/longmemeval_score_retrieval.py --gold $RUNS/lme_s_session.gold.jsonl \
  --ranked $RUNS/wax-vector-minilm-session.ranked.jsonl --name wax-vector --json-out $RUNS/wax-vector.metrics.json
# Reference retrievers (needs torch, transformers, sentence-transformers, rank_bm25)
python3 -I $S/longmemeval_baselines.py --jobs $RUNS/lme_s_session.jobs.jsonl --retriever contriever \
  --cache-dir $RUNS/vec-cache --out $RUNS/baseline-contriever-session.ranked.jsonl
```

To compare the Wax pipeline with a bare retriever on the same model, serve that model
locally and point Wax at it. Vectors come from `scripts/embed_server.py` (mean pooling, as
in the baselines); Wax still does the chunking, text lane and fusion.

```bash
python3 -I $S/embed_server.py --model facebook/contriever --port 8765 &   # torch + transformers
$BIN retrieve --input $RUNS/lme_s_session.jobs.jsonl --output $RUNS/wax-hybrid-contriever.ranked.jsonl \
  --mode hybrid --embedder http://127.0.0.1:8765 --embedder-similarity dot --top-k 300 --concurrency 4
```

Contriever was trained for dot product, so pass `--embedder-similarity dot` (default
`cosine`): Wax then keeps the server's unnormalized vectors and ranks by inner product, as
the bare baseline does. It applies to `--embedder http://...` only.

Without `--rerank`, `retrieve` uses `Memory`'s default reranking: the built-in cross-encoder
(`MiniLMReranker` trait) reranks the top 20 candidates of hybrid searches, fused by
reciprocal rank (k = 10). `--rerank none` turns it off. `--rerank minilm` reranks every search
with the settings below. `--rerank-candidates N` (default 20) sets how many candidates it
scores, `--rerank-fusion rrf:<k> | ce` (default `rrf:10`) how its order is fused with the
retrieval order, and `--rerank-compute cpu | gpu | ane | all` (default `cpu`) where CoreML
runs. Reranked hits carry a `rerank: score S, retrieval rank R` explanation in the output.

```bash
$BIN retrieve --input $RUNS/lme_s_session.jobs.jsonl --output $RUNS/wax-hybrid-e5-rerank.ranked.jsonl \
  --mode hybrid:0.4 --embedder e5 --rerank minilm --rerank-candidates 20 --top-k 300 --concurrency 4
```

`--top-k 300` is deliberate: Wax returns chunks, and several chunks of one session collapse
to one doc id, so a small top-k yields fewer than 50 distinct sessions. 419 of 500 questions
are scored (30 abstention questions and 51 without user-side evidence are skipped, as in
the official code).

`longmemeval_prepare.py --observed-at` gives each doc its session date (`haystack_dates`) as
`observed_at`, which `retrieve` saves as `wax.observed_at`, so `Memory` resolves relative
dates against it ("yesterday" → "yesterday (19 May 2023)"). Without it, jobs carry no dates
and texts are stored as given. `retrieve --relative-dates off` turns the resolution off for
dated jobs too.

## 2. LongMemEval-S QA

Reader `claude-haiku-5-5`, judge `claude-sonnet-5-5`, both through `claude -p` with no tools,
settings, MCP servers, or slash commands. Numbers are comparable to the other rows of this
report, not to papers that used GPT-4o.

```bash
python3 -I $S/longmemeval_qa.py reader --data $DATA/longmemeval/longmemeval_s_cleaned.json \
  --context retrieval --ranked $RUNS/wax-vector-minilm-session.ranked.jsonl --top-k 5 --out reader.jsonl
#   --context oracle --oracle-data $DATA/longmemeval/longmemeval_oracle.json   (evidence sessions only)
python3 -I $S/llm_run.py --input reader.jsonl --output reader.responses.jsonl --model claude-haiku-5-5
python3 -I $S/longmemeval_qa.py judge --data ... --hypotheses reader.responses.jsonl --out judge.jsonl
python3 -I $S/llm_run.py --input judge.jsonl --output judge.responses.jsonl --model claude-sonnet-5-5
python3 -I $S/longmemeval_qa.py score --data ... --judgements judge.responses.jsonl --json-out qa.metrics.json
```

`llm_run.py` is resumable: re-run the same command to retry failed requests.

`reader --prompt wax` swaps LongMemEval's CoT prompt for one type-agnostic prompt that asks the
reader to check every session, list distinct items before counting, prefer the latest session when
a fact changed, do date arithmetic from session dates, ground recommendations in the user's stated
preferences, and say when the history does not hold the answer. It never sees the gold question
type, so it does not lean on labels a deployed memory would not have. The judge prompts are
unchanged. The default stays `--prompt official`, so earlier rows reproduce as they were.

## 3. LoCoMo

```bash
python3 -I $S/locomo.py prepare --data $DATA/locomo/locomo10.json --jobs $RUNS/locomo.jobs.jsonl --gold $RUNS/locomo.gold.jsonl
$BIN retrieve --input $RUNS/locomo.jobs.jsonl --output $RUNS/locomo-wax-vector.ranked.jsonl --mode vector --top-k 100
python3 -I $S/locomo.py recall --gold $RUNS/locomo.gold.jsonl --ranked $RUNS/locomo-wax-vector.ranked.jsonl
python3 -I $S/locomo.py reader --data $DATA/locomo/locomo10.json --gold $RUNS/locomo.gold.jsonl \
  --context retrieval --ranked $RUNS/locomo-wax-vector.ranked.jsonl --top-k 30 --out reader.jsonl   # or --context full
# Default path (e5, store-default text weight, automatic reranker):
#   $BIN retrieve --input $RUNS/locomo.jobs.jsonl --output $RUNS/locomo-wax-default.ranked.jsonl --embedder e5 --top-k 150
# then llm_run.py (haiku), locomo.py judge, llm_run.py (sonnet), locomo.py score
```

Categories 1-4 only (1,540 questions); category 5 has no gold answer.

<<<<<<< ours
**Tuning split.** `reader`, `recall` and `score` take `--split dev|test|all` (default `all`). Dev is
conversations 0-2 (385 questions), test is 3-9 (1,155). Choose settings such as reader top-k on
`dev` and report `test`, so a published score is never the one its settings were picked on.

**Audited labels.** An independent audit ([dial481/locomo-audit](https://github.com/dial481/locomo-audit),
CC BY-NC 4.0, not vendored) found 99 score-corrupting gold answers among the 1,540 questions,
which cap a perfect system at 93.57% J. `prepare --audit errors.json` adds the corrected answer
to those 99 questions. `judge --labels audited` judges only them, and `score --audited-judgements`
replaces their labels, so both scores come from one reader run for 99 extra judge calls.

```bash
curl -L -o $DATA/locomo/errors.json https://raw.githubusercontent.com/dial481/locomo-audit/main/errors.json
python3 -I $S/locomo.py prepare --data $DATA/locomo/locomo10.json --audit $DATA/locomo/errors.json \
  --jobs $RUNS/locomo.jobs.jsonl --gold $RUNS/locomo.gold.jsonl
python3 -I $S/locomo.py judge --gold $RUNS/locomo.gold.jsonl --hypotheses reader.responses.jsonl \
  --labels audited --out judge-audited.jsonl          # then llm_run.py (sonnet)
python3 -I $S/locomo.py score --gold $RUNS/locomo.gold.jsonl --hypotheses reader.responses.jsonl \
  --judgements judge.responses.jsonl --audited-judgements judge-audited.responses.jsonl --split test
```
=======
`reader --prompt wax` lets the reader reason briefly over the dated turns and end with
`Final answer: ...`; the judge and token F1 see only the text after that marker. `--neighbors N`
also shows the N turns before and after each retrieved turn from the same session, so the reader
sees passages instead of single lines. Both are opt-in (defaults `--prompt mem0`, `--neighbors 0`);
report the reader and the context size with any row that uses them.
>>>>>>> theirs

`prepare` gives each turn its session date as `observed_at`, so `retrieve` resolves relative
dates in it (`--relative-dates off` keeps the raw turns). To show the reader the stored,
annotated text, retrieve with `--emit-text` and build the reader prompts with
`reader ... --hit-text`.

### mem0 on LoCoMo

`mem0_locomo.py` runs open-source mem0 (`pip install mem0ai spacy fastembed`, then
`python -m spacy download en_core_web_sm`, in its own venv) through the same reader, judge and
scoring. Ingest follows mem0's own LoCoMo code (two users per conversation, two messages per
`add`, session date as `timestamp` metadata, the run's custom instructions); its extraction
LLM is claude-haiku-5-5 through `claude -p`, embeddings are local all-MiniLM-L6-v2, and the
vector store is mem0's local Qdrant default. The script's docstring lists every difference
from mem0's hosted run.

```bash
PY=/path/to/mem0-venv/bin/python
$PY -I $S/mem0_locomo.py ingest --data $DATA/locomo/locomo10.json --store-dir $RUNS/mem0  # ~6,000 claude -p calls, resumable
$PY -I $S/mem0_locomo.py search --data $DATA/locomo/locomo10.json --gold $RUNS/locomo.gold.jsonl \
  --store-dir $RUNS/mem0 --top-k 30 --out $RUNS/mem0-memories-top30.jsonl         # top 30 per speaker, as mem0's run
$PY -I $S/mem0_locomo.py reader --gold $RUNS/locomo.gold.jsonl --memories $RUNS/mem0-memories-top30.jsonl \
  --prompt wax --out reader.jsonl   # or --prompt mem0: mem0's own answer prompt
# then llm_run.py (haiku), locomo.py judge, llm_run.py (sonnet), locomo.py score, as above
```

## 4. Systems benchmark

```bash
export PERF_DIR=/path/to/perf   # needs a venv at $PERF_DIR/venv with the competitor packages, or set PYTHON
$PERF_DIR/venv/bin/python -I $S/perf_prepare_data.py --download-dir $PERF_DIR/download \
  --out $PERF_DIR/data/msmarco-minilm                                       # 1M passages, ~70 min on MPS
bash $S/perf_run_all.sh                                                     # 1-1.5 h on a quiet M3 Max
```

Run it on an idle machine; `machine.json` records the load average at start. Wax runs at
10k and 100k only: every commit still rewrites the full-text and vector indexes, so ingest
through the public `Memory` API slows as the store grows and 1M is not practical (see the report).
