#!/usr/bin/env python3
"""A small linear model that says which recalled sentences are worth their tokens.

A reranker alone gives "I'm off to have dinner with some friends from the gym" the same near-zero
score as "Wow, that's great!" when neither repeats the question's words. This model adds what the
sentence itself says: how rare its words are, whether it states something about the speaker, names,
numbers and times, or only reacts.

Trained on dev questions only (memory_budget.py's split). Dev results are out of fold: each LoCoMo
conversation, or fifth of the LongMemEval questions, is scored by a model that never saw it.

  tune   --candidates c.jsonl --signals minilm=a.jsonl e5=b.jsonl --budget 750 [--reference-top 30]
  train  --candidates c.jsonl [more.jsonl] --signals ... --out model.json
  apply  --candidates c.jsonl --signals ... --model model.json --out scores.jsonl
         (out-of-fold on dev when --model is left out)
A signal named "...-turn" uses only the score of the whole turn, which needs a quarter of the
reranker calls.
Pack the result with memory_budget.py ... --order density.
"""
import argparse
import json
import math
import re
from collections import Counter

import numpy as np

import memory_budget as budget

REACTIONS = set(
    "wow great awesome amazing cool nice glad love lovely thanks thank congrats congratulations sounds sound good "
    "fantastic wonderful definitely totally absolutely yeah yep sure inspiring proud luck hope excited exciting happy "
    "true agree right really hey hi hello bye soon take care talk later incredible impressive perfect welcome".split()
)
FIRST_PERSON = {"i", "my", "we", "our", "i'm", "i've", "me", "i'd", "we're", "i'll", "we've", "mine"}
SECOND_PERSON = {"you", "your", "you're", "you've", "yours", "you'd"}
TIMES = re.compile(
    r"\b(yesterday|last|week|month|year|years|ago|tomorrow|next|today|since|tonight|weekend|"
    r"(mon|tues|wednes|thurs|fri|satur|sun)day)\b", re.I)
PAST = re.compile(r"\w{2,}ed\b|\b(went|got|bought|made|took|started|had|was|were|been|gave|saw|met|won|lost)\b", re.I)
TOKEN = re.compile(r"[A-Za-z0-9'’]+")
TEXT_FEATURES = ["info", "info_per_word", "log_words", "question", "second_person", "first_person", "reaction_share",
                 "names", "digits", "time", "past", "overlap", "speaker_asked", "first_sentence", "log_rank"]


def logit(value: float) -> float:
    value = min(1 - 1e-6, max(1e-6, value))
    return math.log(value / (1 - value))


def feature_names(signals) -> list:
    return TEXT_FEATURES + [f"{name}.{part}" for name in signals
                            for part in (("turn",) if name.endswith("-turn") else ("turn", "sentence"))]


def features(row: dict, signals: dict) -> tuple:
    """-> ([(doc id, sentence index)], matrix) for one question."""
    documents = Counter(word for doc in row["docs"] for word in budget.content_words(" ".join(doc["sentences"])))
    total = len(row["docs"])
    question = budget.content_words(row["question"])
    keys, matrix = [], []
    for doc in row["docs"]:
        for index, sentence in enumerate(doc["sentences"]):
            raw = [word.replace("’", "'") for word in TOKEN.findall(sentence)]
            words = [word.lower() for word in raw]
            count = max(1, len(words))
            content = {word for word in budget.content_words(sentence) if len(word) > 2 and word not in REACTIONS}
            info = sum(math.log((total + 1) / documents.get(word, 1)) for word in content)
            vector = [
                min(3.0, info / 20), info / count / 3, math.log(count), sentence.rstrip().endswith("?"),
                bool(SECOND_PERSON & set(words)), bool(FIRST_PERSON & set(words)),
                sum(word in REACTIONS for word in words) / count,
                min(3, sum(word[0].isupper() and word.lower() not in FIRST_PERSON for word in raw[1:])),
                any(character.isdigit() for character in sentence), bool(TIMES.search(sentence)),
                bool(PAST.search(sentence)), len(question & content) / max(1, len(question)),
                doc["speaker"].lower() in question, index == 0, math.log(doc["rank"] + 1),
            ]
            for name, scores in signals.items():
                entry = scores[row["qid"]][doc["id"]]
                parts = [entry["rank"]] if name.endswith("-turn") else [entry["rank"], entry["keep"][index]]
                vector += [part * 10 if name.startswith("e5") else logit(part) for part in parts]
            keys.append((doc["id"], index))
            matrix.append([float(value) for value in vector])
    return keys, np.array(matrix)


def labels(row: dict) -> tuple:
    """1 for evidence sentences that hold a word of the answer; half weight for the whole turn when
    none does (dates, inferences)."""
    answer, evidence = budget.content_words(row["answer"]), set(row["evidence"])
    target, weight = [], []
    for doc in row["docs"]:
        hits = [doc["id"] in evidence and bool(answer & budget.content_words(s)) for s in doc["sentences"]]
        for hit in hits:
            loose = doc["id"] in evidence and not any(hits)
            target.append(float(hit or loose))
            weight.append(0.5 if loose else 1.0)
    return np.array(target), np.array(weight)


def fit(matrix: np.ndarray, target: np.ndarray, weight: np.ndarray, ridge: float = 1.0) -> dict:
    mean, scale = matrix.mean(0), matrix.std(0) + 1e-9
    scaled = np.hstack([np.ones((len(matrix), 1)), (matrix - mean) / scale])
    beta = np.zeros(scaled.shape[1])
    for _ in range(25):
        p = 1 / (1 + np.exp(-np.clip(scaled @ beta, -30, 30)))
        hessian = (scaled * (weight * p * (1 - p))[:, None]).T @ scaled + ridge * np.eye(len(beta))
        beta += np.linalg.solve(hessian, scaled.T @ (weight * (target - p)) - ridge * beta)
    weights = beta[1:] / scale
    return {"bias": float(beta[0] - weights @ mean), "weights": weights.tolist(), "scaled": beta[1:].round(3).tolist()}


def predict(model: dict, matrix: np.ndarray) -> np.ndarray:
    return 1 / (1 + np.exp(-np.clip(matrix @ np.array(model["weights"]) + model["bias"], -30, 30)))


def fold(row: dict) -> str:
    if row["bench"] == "locomo":
        return row["qid"].split("_")[0]
    return str(sum(map(ord, row["qid"])) % 5)


def stack(cache: list) -> tuple:
    return (np.vstack([item[2] for item in cache]), np.concatenate([item[3][0] for item in cache]),
            np.concatenate([item[3][1] for item in cache]))


def prepare(rows: list, signals: dict) -> list:
    return [(row, *features(row, signals), labels(row)) for row in rows]


def out_of_fold(cache: list) -> dict:
    """{qid: scores} where each question is scored by a model trained on the other folds."""
    results = {}
    for held in sorted({fold(item[0]) for item in cache}):
        model = fit(*stack([item for item in cache if fold(item[0]) != held]))
        for row, keys, matrix, _ in cache:
            if fold(row) == held:
                results[row["qid"]] = as_scores(row, keys, predict(model, matrix))
    return results


def as_scores(row: dict, keys: list, values: np.ndarray) -> dict:
    docs = {doc["id"]: {"rank": 0.0, "keep": [0.0] * len(doc["sentences"])} for doc in row["docs"]}
    for (doc_id, index), value in zip(keys, values):
        docs[doc_id]["keep"][index] = round(float(value), 6)
        docs[doc_id]["rank"] = max(docs[doc_id]["rank"], round(float(value), 6))
    return docs


def useful_kept(rows: list, kept_by_qid: dict) -> float:
    """Share of answer-bearing evidence sentences kept, averaged over questions that have one."""
    shares = []
    for row in rows:
        target, weight = labels(row)
        keys = [(doc["id"], index) for doc in row["docs"] for index in range(len(doc["sentences"]))]
        wanted = [key for key, t, w in zip(keys, target, weight) if t and w == 1]
        if wanted:
            kept = kept_by_qid[row["qid"]]
            shares.append(sum(index in kept.get(doc_id, ()) for doc_id, index in wanted) / len(wanted))
    return sum(shares) / len(shares)


def report(name: str, rows: list, scores: dict, args: argparse.Namespace) -> None:
    result = budget.measure(rows, scores, args)
    kept = {row["qid"]: budget.pack(row, scores.get(row["qid"], {}), args)[0] for row in rows}
    print(f"{name}: useful {useful_kept(rows, kept):.4f} evidence_text {result['evidence_text']} "
          f"answer_words {result['answer_words']} all_evidence {result['all_evidence']} turns {result['turns']} "
          f"tokens {result['median_tokens']}/{result['max_tokens']}")


def load_signals(pairs: list) -> dict:
    return {name: budget.load_scores(path) for name, path in (pair.split("=", 1) for pair in pairs)}


def packing(args: argparse.Namespace, **changes) -> argparse.Namespace:
    values = {"budget": args.budget, "count_system": False, "rrf_k": 10, "order": "density", "whole": 0,
              "threshold": 0.0, "floor": 0.0, "refill": True, "density": 0.5, **changes}
    return argparse.Namespace(**values)


def tune(args: argparse.Namespace) -> None:
    rows = [row for row in budget.load_jsonl(args.candidates[0]) if row["dev"]]
    signals = load_signals(args.signals)
    top = {row["qid"]: {doc["id"]: set(range(len(doc["sentences"]))) for doc in row["docs"]
                        if doc["rank"] < args.reference_top} for row in rows}
    print(f"reference, first {args.reference_top} whole: useful {useful_kept(rows, top):.4f}")
    report("whole turns, no scores", rows, {}, packing(args, order="retrieval"))
    for name, scores in signals.items():
        report(f"{name} alone, rrf whole=8 t=0.02", rows, scores, packing(args, order="rrf", whole=8, threshold=0.02))
    subsets = [[name] for name in signals] + ([list(signals)] if len(signals) > 1 else [])
    subsets += [[a, b] for i, a in enumerate(signals) for b in list(signals)[i + 1:]] if len(signals) > 2 else []
    for subset in [[], *subsets]:
        cache = prepare(rows, {name: signals[name] for name in subset})
        scores = out_of_fold(cache)
        for density in (0.0, 0.25, 0.5, 0.75, 1.0):
            report(f"model({'+'.join(subset) or 'text only'}) density={density}", rows, scores, packing(args, density=density))
        model = fit(*stack(cache))
        names = feature_names(subset)
        print("   weights", dict(zip(names, model["scaled"])))


def train(args: argparse.Namespace) -> None:
    signals = load_signals(args.signals)
    rows = [row for path in args.candidates for row in budget.load_jsonl(path) if row["dev"]]
    model = fit(*stack(prepare(rows, signals)))
    model["features"] = feature_names(signals)
    with open(args.out, "w") as handle:
        json.dump(model, handle, indent=1)


def apply(args: argparse.Namespace) -> None:
    signals = load_signals(args.signals)
    rows = [row for path in args.candidates for row in budget.load_jsonl(path)]
    if args.model:
        model = json.load(open(args.model))
        scored = {}
        for row in rows:
            keys, matrix = features(row, signals)
            scored[row["qid"]] = as_scores(row, keys, predict(model, matrix))
    else:
        scored = out_of_fold(prepare([row for row in rows if row["dev"]], signals))
    with open(args.out, "w") as out:
        for qid, docs in scored.items():
            out.write(json.dumps({"qid": qid, "docs": docs}) + "\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("tune", "train", "apply"):
        p = sub.add_parser(name)
        p.add_argument("--candidates", nargs="+", required=True)
        p.add_argument("--signals", nargs="*", default=[], help="name=scores.jsonl")
        if name == "tune":
            p.add_argument("--budget", type=int, required=True)
            p.add_argument("--reference-top", type=int, default=30)
        else:
            p.add_argument("--out", required=True)
        if name == "apply":
            p.add_argument("--model")
    args = parser.parse_args()
    {"tune": tune, "train": train, "apply": apply}[args.command](args)


if __name__ == "__main__":
    main()
