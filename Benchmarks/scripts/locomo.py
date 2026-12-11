#!/usr/bin/env python3
"""LoCoMo benchmark for Wax: retrieval jobs, evidence recall, reader/judge prompts, scores.

Protocol follows Mem0's published LoCoMo evaluation (mem0ai/mem0 evaluation/,
commit aae5989e, later moved to mem0ai/memory-benchmarks):
- questions in categories 1-4 only (category 5, adversarial, has no gold answer);
- reader prompt: the RAG / full-context prompt from evaluation/src/rag.py, with
  context lines "<session date> | <speaker>: <text>";
- judge: ACCURACY_PROMPT from evaluation/metrics/llm_judge.py (CORRECT / WRONG);
- F1: the set-of-tokens F1 from evaluation/metrics/utils.py.

Category ids as used by Mem0: 1 multi-hop, 2 temporal, 3 open-domain, 4 single-hop.

Steps:
  prepare   --data locomo10.json --jobs jobs.jsonl --gold gold.jsonl
  recall    --gold gold.jsonl --ranked ranked.jsonl          (evidence-turn recall@k)
  reader    --data locomo10.json --gold gold.jsonl --context {retrieval,full}
            [--ranked ranked.jsonl --top-k 30 [--hit-text] [--neighbors N]] [--prompt mem0|wax]
            --out reader.requests.jsonl
            (--hit-text: each turn's text as Wax stored it, from `wax-bench --emit-text`)
  judge     --gold gold.jsonl --hypotheses reader.responses.jsonl --out judge.requests.jsonl
  score     --gold gold.jsonl --hypotheses reader.responses.jsonl --judgements judge.responses.jsonl
"""
import argparse
import json
import re
from collections import defaultdict
from datetime import datetime

CATEGORY_NAMES = {1: "multi-hop", 2: "temporal", 3: "open-domain", 4: "single-hop"}

# Fixed tuning split: choose settings on DEV_CONVERSATIONS only and report on the rest, so a
# reported score is never the one its settings were picked on.
DEV_CONVERSATIONS = {0, 1, 2}


def in_split(entry: dict, split: str) -> bool:
    if split == "all":
        return True
    is_dev = entry["conv"] in DEV_CONVERSATIONS
    return is_dev if split == "dev" else not is_dev

READER_SYSTEM = (
    "You are a helpful assistant that can answer questions based on the provided context."
    "If the question involves timing, use the conversation date for reference."
    "Provide the shortest possible answer."
    "Use words directly from the conversation when possible."
    "Avoid using subjects in your answer."
)
READER_PROMPT = "\n# Question: \n{question}\n\n# Context: \n{context}\n\n# Short answer:\n"

# Wax reader (--prompt wax): reason over the dated turns first, then a short final answer. The
# judge and F1 see only the text after "Final answer:" (see final_answer), so answers stay short.
WAX_READER_SYSTEM = (
    "You answer questions about a long conversation between two people, using only the conversation "
    "excerpts provided. Each line is '<session date> | <speaker>: <text>'."
)
WAX_READER_PROMPT = (
    "# Question:\n{question}\n\n# Context:\n{context}\n\n"
    "# Instructions:\n"
    "1. Quote the lines that bear on the question. The answer may need facts from several lines or sessions; "
    "combine them.\n"
    "2. For time questions, resolve relative words (\"yesterday\", \"last week\", \"next month\") against the "
    "session date of the line they appear in, and give an absolute date, month or year.\n"
    "3. If the question asks what someone would likely do, like or be, infer it from what they said about "
    "themselves.\n"
    "4. Use words from the conversation where possible.\n"
    "Think briefly, then end with one line: \"Final answer: <shortest complete answer>\".\n"
)
READERS = {"mem0": (READER_SYSTEM, READER_PROMPT), "wax": (WAX_READER_SYSTEM, WAX_READER_PROMPT)}


def final_answer(response: str) -> str:
    """The text after the last "Final answer:" marker, or the whole response if there is none."""
    match = list(re.finditer(r"final answer\s*:\s*", response, flags=re.IGNORECASE))
    if not match:
        return response.strip()
    return response[match[-1].end():].strip().strip("*").strip()

ACCURACY_PROMPT = """
Your task is to label an answer to a question as ’CORRECT’ or ’WRONG’. You will be given the following data:
    (1) a question (posed by one user to another user),
    (2) a ’gold’ (ground truth) answer,
    (3) a generated answer
which you will score as CORRECT/WRONG.

The point of the question is to ask about something one user should know about the other user based on their prior conversations.
The gold answer will usually be a concise and short answer that includes the referenced topic, for example:
Question: Do you remember what I got the last time I went to Hawaii?
Gold answer: A shell necklace
The generated answer might be much longer, but you should be generous with your grading - as long as it touches on the same topic as the gold answer, it should be counted as CORRECT.

For time related questions, the gold answer will be a specific date, month, year, etc. The generated answer might be much longer or use relative time references (like "last Tuesday" or "next month"), but you should be generous with your grading - as long as it refers to the same date or time period as the gold answer, it should be counted as CORRECT. Even if the format differs (e.g., "May 7th" vs "7 May"), consider it CORRECT if it's the same date.

Now it's time for the real question:
Question: {question}
Gold answer: {gold_answer}
Generated answer: {generated_answer}

First, provide a short (one sentence) explanation of your reasoning, then finish with CORRECT or WRONG.
Do NOT include both CORRECT and WRONG in your response, or it will break the evaluation script.

Just return the label CORRECT or WRONG in a json format with the key as "label".
"""


def load_jsonl(path: str) -> list:
    with open(path) as handle:
        return [json.loads(line) for line in handle]


def conversation_turns(sample: dict) -> list:
    """All turns in order, each with its session date."""
    conversation = sample["conversation"]
    session_numbers = sorted(
        int(key.split("_")[1])
        for key in conversation
        if re.fullmatch(r"session_\d+", key)
    )
    turns = []
    for number in session_numbers:
        date = conversation[f"session_{number}_date_time"]
        for turn in conversation[f"session_{number}"]:
            turns.append({"id": turn["dia_id"], "speaker": turn["speaker"], "text": turn["text"], "date": date})
    return turns


def observed_date(session_date: str) -> str:
    """LoCoMo session dates ("1:56 pm on 8 May, 2023") as yyyy-MM-dd."""
    return datetime.strptime(session_date, "%I:%M %p on %d %B, %Y").date().isoformat()


def parse_evidence(evidence: list) -> list:
    """LoCoMo evidence ids are mostly "D<session>:<turn>"; a few entries pack several ids."""
    ids = []
    for entry in evidence:
        ids.extend(re.findall(r"D\d+:\d+", entry))
    return ids


def load_audit(path: str) -> dict:
    """Score-corrupting corrections from the LoCoMo audit (github.com/dial481/locomo-audit,
    errors.json, CC BY-NC 4.0; not vendored here): {(conv, qa index): (corrected answer, error type, audited question text)}.
    Citation-only issues (WRONG_CITATION), whose golden answer is right, are left out."""
    with open(path) as handle:
        errors = json.load(handle)
    corrections = {}
    for error in errors:
        match = re.fullmatch(r"locomo_(\d+)_qa(\d+)", error["question_id"])
        # The audit counts 99 score-corrupting errors; WRONG_CITATION entries only fix evidence ids.
        if not match or error["error_type"] == "WRONG_CITATION":
            continue
        corrections[(int(match.group(1)), int(match.group(2)))] = (
            str(error["correct_answer"]), error["error_type"], error["question"]
        )
    return corrections


def prepare(args: argparse.Namespace) -> None:
    with open(args.data) as handle:
        samples = json.load(handle)
    corrections = load_audit(args.audit) if args.audit else {}
    with open(args.jobs, "w") as jobs_out, open(args.gold, "w") as gold_out:
        for conv_index, sample in enumerate(samples):
            turns = conversation_turns(sample)
            known = {turn["id"] for turn in turns}
            queries = []
            for q_index, qa in enumerate(sample["qa"]):
                if qa["category"] == 5:
                    continue
                qid = f"conv{conv_index}_q{q_index}"
                queries.append({"qid": qid, "query": qa["question"]})
                record = {
                    "qid": qid,
                    "conv": conv_index,
                    "category": qa["category"],
                    "question": qa["question"],
                    "answer": str(qa["answer"]),
                    "evidence": [doc for doc in parse_evidence(qa["evidence"]) if doc in known],
                }
                correction = corrections.get((conv_index, q_index))
                if correction:
                    answer, error_type, audited_question = correction
                    if qa["question"] != audited_question:
                        raise SystemExit(f"audit entry does not match {qid}: {audited_question!r}")
                    record["answer_audited"], record["audit_error"] = answer, error_type
                gold_out.write(json.dumps(record) + "\n")
            docs = [
                {"id": turn["id"], "text": f"{turn['speaker']}: {turn['text']}", "observed_at": observed_date(turn["date"])}
                for turn in turns
            ]
            jobs_out.write(json.dumps({"queries": queries, "docs": docs}) + "\n")


def recall(args: argparse.Namespace) -> None:
    gold = {entry["qid"]: entry for entry in load_jsonl(args.gold)}
    ranked = {entry["qid"]: entry["ranked"] for entry in load_jsonl(args.ranked)}
    ks = [5, 10, 20, 30, 50]
    totals = defaultdict(float)
    scored = 0
    for qid, entry in gold.items():
        if not entry["evidence"] or not in_split(entry, args.split):
            continue
        scored += 1
        for k in ks:
            top = set(ranked[qid][:k])
            totals[f"recall_all@{k}"] += float(all(doc in top for doc in entry["evidence"]))
            totals[f"recall_any@{k}"] += float(any(doc in top for doc in entry["evidence"]))
    report = {"scored_questions": scored, **{key: value / scored for key, value in totals.items()}}
    print(json.dumps(report, indent=2))
    if args.json_out:
        with open(args.json_out, "w") as handle:
            json.dump(report, handle, indent=2)


HIGHLIGHT_MARKS = str.maketrans("", "", "\ue000\ue001")


def stored_text(raw: str, hit: str = None) -> str:
    """The text Wax stored for a turn, from its hit text: the raw turn unless Wax changed more
    than the search highlight marks and the surrounding whitespace it trims."""
    if hit is None:
        return raw
    hit = hit.translate(HIGHLIGHT_MARKS)
    return raw if hit.strip() == raw.strip() else hit


def context_lines(turns: list, hit_text: dict = None) -> str:
    """One line per turn; with `hit_text`, the turn's text as Wax stored it (see stored_text)."""
    lines = []
    for turn in turns:
        raw = f"{turn['speaker']}: {turn['text']}"
        text = stored_text(raw, (hit_text or {}).get(turn["id"]))
        lines.append(f"{turn['date']} | {text}\n")
    return "".join(lines)


def reader(args: argparse.Namespace) -> None:
    with open(args.data) as handle:
        samples = json.load(handle)
    turns_by_conv = [conversation_turns(sample) for sample in samples]
    ranked = {}
    hit_text = {}
    if args.context == "retrieval":
        for entry in load_jsonl(args.ranked):
            ranked[entry["qid"]] = entry["ranked"]
            if args.hit_text:
                texts = {}
                for hit in entry.get("hits", []):
                    texts.setdefault(hit["id"], hit.get("text"))
                hit_text[entry["qid"]] = texts
    with open(args.out, "w") as out:
        for entry in load_jsonl(args.gold):
            if not in_split(entry, args.split):
                continue
            turns = turns_by_conv[entry["conv"]]
            if args.context == "retrieval":
                keep = set(ranked[entry["qid"]][: args.top_k])
                if args.neighbors:
                    # Add the turns around each hit, as a reader would see a passage, not a line.
                    position = {turn["id"]: index for index, turn in enumerate(turns)}
                    for turn_id in list(keep):
                        if turn_id not in position:
                            continue
                        index = position[turn_id]
                        for other in turns[max(0, index - args.neighbors): index + args.neighbors + 1]:
                            if other["date"] == turns[index]["date"]:
                                keep.add(other["id"])
                # Chronological order, as the turns appeared in the conversation.
                selected = [turn for turn in turns if turn["id"] in keep]
            else:
                selected = turns
            system, template = READERS[args.prompt]
            prompt = template.format(
                question=entry["question"], context=context_lines(selected, hit_text.get(entry["qid"]))
            )
            out.write(json.dumps({"id": entry["qid"], "system": system, "prompt": prompt}) + "\n")


def judge(args: argparse.Namespace) -> None:
    gold = {entry["qid"]: entry for entry in load_jsonl(args.gold)}
    with open(args.out, "w") as out:
        for hypothesis in load_jsonl(args.hypotheses):
            if hypothesis.get("error"):
                continue
            entry = gold[hypothesis["id"]]
            if args.labels == "audited":
                if "answer_audited" not in entry:
                    continue
                gold_answer = entry["answer_audited"]
            else:
                gold_answer = entry["answer"]
            prompt = ACCURACY_PROMPT.format(
                question=entry["question"], gold_answer=gold_answer,
                generated_answer=final_answer(hypothesis["response"]),
            )
            out.write(json.dumps({"id": hypothesis["id"], "prompt": prompt}) + "\n")


def simple_tokenize(text: str) -> list:
    return str(text).lower().replace(".", " ").replace(",", " ").replace("!", " ").replace("?", " ").split()


def token_f1(prediction: str, reference: str) -> float:
    predicted, expected = set(simple_tokenize(prediction)), set(simple_tokenize(reference))
    if not predicted or not expected:
        return 0.0
    common = predicted & expected
    if not common:
        return 0.0
    precision, recall_value = len(common) / len(predicted), len(common) / len(expected)
    return 2 * precision * recall_value / (precision + recall_value)


def judge_label(response: str) -> int:
    match = re.search(r'"label"\s*:\s*"(CORRECT|WRONG)"', response)
    if match:
        return int(match.group(1) == "CORRECT")
    return int("CORRECT" in response and "WRONG" not in response)


def score(args: argparse.Namespace) -> None:
    gold = {entry["qid"]: entry for entry in load_jsonl(args.gold)}
    hypotheses = {entry["id"]: entry for entry in load_jsonl(args.hypotheses) if not entry.get("error")}
    judgements = {entry["id"]: entry for entry in load_jsonl(args.judgements) if not entry.get("error")}
    audited = {}
    if args.audited_judgements:
        audited = {entry["id"]: entry for entry in load_jsonl(args.audited_judgements) if not entry.get("error")}
        expected = {qid for qid, entry in gold.items() if "answer_audited" in entry and in_split(entry, args.split)}
        missing_audited = (expected & set(hypotheses)) - set(audited)
        if missing_audited:
            raise SystemExit(
                f"{len(missing_audited)} audited questions have no audited judgement, e.g. {sorted(missing_audited)[:3]}"
            )
    gold = {qid: entry for qid, entry in gold.items() if in_split(entry, args.split)}
    by_category = defaultdict(lambda: {"j": [], "f1": []})
    for qid, entry in gold.items():
        if qid not in judgements or qid not in hypotheses:
            continue
        bucket = by_category[entry["category"]]
        corrected = bool(audited) and "answer_audited" in entry
        judged = audited[qid] if corrected else judgements[qid]
        reference = entry["answer_audited"] if corrected else entry["answer"]
        bucket["j"].append(judge_label(judged["response"]))
        bucket["f1"].append(token_f1(final_answer(hypotheses[qid]["response"]), reference))
    all_j = [value for bucket in by_category.values() for value in bucket["j"]]
    all_f1 = [value for bucket in by_category.values() for value in bucket["f1"]]
    report = {
        "split": args.split,
        "labels": "audited" if audited else "original",
        "judged": len(all_j),
        "missing": len(gold) - len(all_j),
        "j": sum(all_j) / len(all_j),
        "f1": sum(all_f1) / len(all_f1),
        "per_category": {
            f"{category} {CATEGORY_NAMES[category]}": {
                "j": sum(bucket["j"]) / len(bucket["j"]),
                "f1": sum(bucket["f1"]) / len(bucket["f1"]),
                "n": len(bucket["j"]),
            }
            for category, bucket in sorted(by_category.items())
        },
    }
    print(json.dumps(report, indent=2))
    if args.json_out:
        with open(args.json_out, "w") as handle:
            json.dump(report, handle, indent=2)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("prepare")
    p.add_argument("--data", required=True)
    p.add_argument("--jobs", required=True)
    p.add_argument("--gold", required=True)
    p.add_argument("--audit", help="LoCoMo audit errors.json: adds answer_audited to corrected questions")
    p = sub.add_parser("recall")
    p.add_argument("--gold", required=True)
    p.add_argument("--ranked", required=True)
    p.add_argument("--split", choices=["all", "dev", "test"], default="all", help="dev: conversations 0-2 (tune here); test: 3-9 (report here)")
    p.add_argument("--json-out")
    p = sub.add_parser("reader")
    p.add_argument("--data", required=True)
    p.add_argument("--gold", required=True)
    p.add_argument("--context", choices=["retrieval", "full"], required=True)
    p.add_argument("--ranked")
    p.add_argument("--top-k", type=int, default=30)
    p.add_argument("--hit-text", action="store_true")
    p.add_argument("--split", choices=["all", "dev", "test"], default="all", help="dev: conversations 0-2 (tune here); test: 3-9 (report here)")
    p.add_argument("--prompt", choices=sorted(READERS), default="mem0",
                   help="mem0: Mem0's short-answer RAG prompt (default). wax: brief reasoning, then a final answer.")
    p.add_argument("--neighbors", type=int, default=0,
                   help="with --context retrieval: also show N turns before and after each hit, same session")
    p.add_argument("--out", required=True)
    p = sub.add_parser("judge")
    p.add_argument("--gold", required=True)
    p.add_argument("--hypotheses", required=True)
    p.add_argument("--labels", choices=["original", "audited"], default="original",
                   help="audited: judge only the audit-corrected questions against answer_audited")
    p.add_argument("--out", required=True)
    p = sub.add_parser("score")
    p.add_argument("--gold", required=True)
    p.add_argument("--hypotheses", required=True)
    p.add_argument("--judgements", required=True)
    p.add_argument("--audited-judgements", help="judge --labels audited output; replaces the corrected questions' labels")
    p.add_argument("--split", choices=["all", "dev", "test"], default="all", help="dev: conversations 0-2 (tune here); test: 3-9 (report here)")
    p.add_argument("--json-out")
    args = parser.parse_args()
    {"prepare": prepare, "recall": recall, "reader": reader, "judge": judge, "score": score}[args.command](args)


if __name__ == "__main__":
    main()
