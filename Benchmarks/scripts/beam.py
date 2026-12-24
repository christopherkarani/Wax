#!/usr/bin/env python3
"""BEAM benchmark for Wax: retrieval jobs, reader prompts, rubric judge, event-ordering scoring.

Protocol follows the BEAM code (github.com/mohammadtavakoli78/BEAM, MIT, commit b2da22ea):
- chunks: one doc per turn, "ROLE: content \\n\\n" per message (create_chunking, turn_chunk);
- reader: answer_generation_for_rag from src/prompts.py, context = retrieved turns in rank order
  until len(context) // 3.5 reaches 29,000 (handling_context);
- judge: unified_llm_judge_base_prompt once per rubric item, score 0 / 0.5 / 1, question score =
  mean over its rubric items (compute_metrics.py);
- event ordering: the response split on newlines, each line matched to the first unused rubric
  item the LLM equivalence check accepts, then Kendall tau-b over the union, normalized to
  (tau + 1) / 2; the reported score is tau_norm (report_results.py);
- overall: per-ability mean over all questions, then the mean of the ten abilities.

Prompts are read from the BEAM checkout's src/prompts.py with `ast` (never imported or run).
10M chats (plan-* layout) are not supported yet.

Steps:
  prepare      --beam DIR --size 100K|500K|1M [--chats 1,2,...] --jobs jobs.jsonl --gold gold.jsonl
  reader       --beam DIR --gold gold.jsonl --jobs jobs.jsonl [--context full | --ranked ranked.jsonl [--top-k 5]]
               --out reader.requests.jsonl
  judge        --beam DIR --gold gold.jsonl --hypotheses reader.responses.jsonl --out judge.requests.jsonl
  score        --gold gold.jsonl --hypotheses reader.responses.jsonl --judgements judge.responses.jsonl
               [--json-out metrics.json]

judge writes rubric prompts and, for event ordering, one equivalence prompt per (response line,
rubric item) pair, so the greedy alignment can be replayed offline in `score`.
"""
import argparse
import ast
import json
import os
import re
from collections import defaultdict
from datetime import datetime

ABILITIES = [
    "abstention", "contradiction_resolution", "event_ordering", "information_extraction",
    "instruction_following", "knowledge_update", "multi_session_reasoning", "preference_following",
    "summarization", "temporal_reasoning",
]
READER_MAX_TOKENS = 29000

EQUIVALENCE_SYSTEM = """
            You are a binary classifier.
            If the TWO snippets describe the SAME event/fact, reply **YES**
            Otherwise reply **NO**. No extra words.
            DO NOT provide any exaplanation.
        """
EQUIVALENCE_USER = """First snippet: {first} \n
                       Second snippet: {second}
                    """


def load_jsonl(path: str) -> list:
    with open(path) as handle:
        return [json.loads(line) for line in handle]


def beam_prompts(beam_dir: str) -> dict:
    """String constants from BEAM's src/prompts.py, parsed without executing it."""
    with open(os.path.join(beam_dir, "src", "prompts.py")) as handle:
        tree = ast.parse(handle.read())
    wanted = {"unified_llm_judge_base_prompt", "answer_generation_for_rag"}
    found = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            name = node.targets[0].id
            if name in wanted and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                found[name] = node.value.value
    missing = wanted - set(found)
    if missing:
        raise SystemExit(f"prompts not found in {beam_dir}/src/prompts.py: {sorted(missing)}")
    return found


def anchor_date(anchor: str):
    try:
        return datetime.strptime(anchor, "%B-%d-%Y").strftime("%Y-%m-%d")
    except (TypeError, ValueError):
        return None


def chat_dirs(beam_dir: str, size: str, chats: str) -> list:
    root = os.path.join(beam_dir, "chats", size)
    names = sorted((name for name in os.listdir(root) if name.isdigit()), key=int)
    if chats:
        keep = set(chats.split(","))
        names = [name for name in names if name in keep]
    return [(name, os.path.join(root, name)) for name in names]


def prepare(args: argparse.Namespace) -> None:
    if args.size == "10M":
        raise SystemExit("10M chats are not supported yet")
    with open(args.jobs, "w") as jobs_out, open(args.gold, "w") as gold_out:
        for chat, path in chat_dirs(args.beam, args.size, args.chats):
            with open(os.path.join(path, "chat.json")) as handle:
                batches = json.load(handle)
            docs = []
            for batch_index, batch in enumerate(batches):
                anchor = None
                for turn in batch["turns"]:
                    for message in turn:
                        anchor = anchor or anchor_date(message.get("time_anchor"))
                for turn_index, turn in enumerate(batch["turns"]):
                    text = "".join(f"{message['role'].upper()}: {message['content']} \n\n" for message in turn)
                    doc = {"id": f"{args.size}-{chat}-b{batch_index}-t{turn_index}", "text": text}
                    if anchor:
                        doc["observed_at"] = anchor
                    docs.append(doc)
            with open(os.path.join(path, "probing_questions", "probing_questions.json")) as handle:
                probes = json.load(handle)
            queries = []
            for ability in ABILITIES:
                for index, probe in enumerate(probes.get(ability, [])):
                    qid = f"{args.size}-{chat}-{ability}-{index}"
                    queries.append({"qid": qid, "query": probe["question"]})
                    gold_out.write(json.dumps({
                        "qid": qid, "size": args.size, "chat": chat, "ability": ability,
                        "question": probe["question"], "rubric": probe["rubric"],
                    }) + "\n")
            jobs_out.write(json.dumps({"queries": queries, "docs": docs}) + "\n")


FULL_CONTEXT_QUESTION = """
            NOTE: Only provide the answer without any explanations. 
            Question: {question}"""


def reader(args: argparse.Namespace) -> None:
    template = beam_prompts(args.beam)["answer_generation_for_rag"]
    texts = {}
    transcripts = {}
    for job in load_jsonl(args.jobs):
        transcript = "".join(doc["text"] for doc in job["docs"])
        for doc in job["docs"]:
            texts[doc["id"]] = doc["text"]
        for query in job["queries"]:
            transcripts[query["qid"]] = transcript
    ranked = {}
    if args.context == "retrieval":
        if not args.ranked:
            raise SystemExit("--context retrieval needs --ranked")
        ranked = {entry["qid"]: entry["ranked"] for entry in load_jsonl(args.ranked)}
    with open(args.out, "w") as out:
        for entry in load_jsonl(args.gold):
            if args.context == "full":
                # BEAM's long-context baseline: the whole chat, then the question with its NOTE.
                prompt = transcripts[entry["qid"]] + FULL_CONTEXT_QUESTION.format(question=entry["question"])
                out.write(json.dumps({"id": entry["qid"], "prompt": prompt}) + "\n")
                continue
            context = ""
            for doc_id in ranked[entry["qid"]][: args.top_k]:
                text = texts[doc_id]
                if len(context + text) // 3.5 < READER_MAX_TOKENS:
                    context += text
            prompt = template.replace("<context>", context).replace("<question>", entry["question"])
            out.write(json.dumps({"id": entry["qid"], "prompt": prompt}) + "\n")


def response_lines(response: str) -> list:
    return response.split("\n")


def judge(args: argparse.Namespace) -> None:
    template = beam_prompts(args.beam)["unified_llm_judge_base_prompt"]
    gold = {entry["qid"]: entry for entry in load_jsonl(args.gold)}
    with open(args.out, "w") as out:
        for hypothesis in load_jsonl(args.hypotheses):
            if hypothesis.get("error"):
                continue
            entry = gold[hypothesis["id"]]
            response = hypothesis["response"]
            for index, item in enumerate(entry["rubric"]):
                prompt = template.replace("<rubric_item>", item).replace("<llm_response>", response)
                out.write(json.dumps({"id": f"{entry['qid']}|rubric|{index}", "prompt": prompt}) + "\n")
            if entry["ability"] == "event_ordering":
                for line_index, line in enumerate(response_lines(response)):
                    for item_index, item in enumerate(entry["rubric"]):
                        out.write(json.dumps({
                            "id": f"{entry['qid']}|eq|{line_index}|{item_index}",
                            "system": EQUIVALENCE_SYSTEM,
                            "prompt": EQUIVALENCE_USER.format(first=item, second=line),
                        }) + "\n")


def parse_score(response: str) -> float:
    text = response.strip()
    fenced = re.search(r"```(?:json)?\s*(\{.*\})\s*```", text, re.DOTALL)
    if fenced:
        text = fenced.group(1)
    try:
        return float(json.loads(text)["score"])
    except (ValueError, KeyError, TypeError):
        match = re.search(r'"score"\s*:\s*\[?\s*([01](?:\.\d+)?)', text)
        if not match:
            raise ValueError(f"no score in judge response: {response[:200]!r}")
        return float(match.group(1))


def kendall_tau_b(x: list, y: list) -> float:
    """scipy.stats.kendalltau(x, y, variant='b') for small lists, without scipy."""
    concordant = discordant = ties_x = ties_y = 0
    n = len(x)
    for i in range(n):
        for j in range(i + 1, n):
            dx, dy = x[i] - x[j], y[i] - y[j]
            if dx == 0 and dy == 0:
                continue
            if dx == 0:
                ties_x += 1
            elif dy == 0:
                ties_y += 1
            elif (dx > 0) == (dy > 0):
                concordant += 1
            else:
                discordant += 1
    denominator = ((concordant + discordant + ties_x) * (concordant + discordant + ties_y)) ** 0.5
    if denominator == 0:
        return float("nan")
    return (concordant - discordant) / denominator


def event_ordering_tau_norm(rubric: list, lines: list, equivalent) -> float:
    """BEAM's event_ordering_score with align_type="llm"; equivalent(line_index, item_index)."""
    used = set()
    system = []
    for line_index, line in enumerate(lines):
        matched = None
        for item_index in range(len(rubric)):
            if item_index in used:
                continue
            if equivalent(line_index, item_index):
                matched = item_index
                break
        if matched is not None:
            system.append(rubric[matched])
            used.add(matched)
        else:
            system.append(line)
    union = list(dict.fromkeys(rubric + system))
    tie_rank = len(union) + 1

    def to_rank(sequence):
        ranks = {item: position + 1 for position, item in enumerate(sequence)}
        return [ranks.get(item, tie_rank) for item in union]

    tau = kendall_tau_b(to_rank(rubric), to_rank(system))
    # scipy returns nan for constant input; BEAM's `if tau_b is not None` keeps nan, which then
    # propagates into the average. Count it as 0 so one degenerate answer cannot poison a mean.
    return 0.0 if tau != tau else (tau + 1) / 2


def score(args: argparse.Namespace) -> None:
    gold = {entry["qid"]: entry for entry in load_jsonl(args.gold)}
    hypotheses = {entry["id"]: entry for entry in load_jsonl(args.hypotheses) if not entry.get("error")}
    judged = {entry["id"]: entry["response"] for entry in load_jsonl(args.judgements) if not entry.get("error")}
    per_ability = defaultdict(list)
    missing = []
    for qid, entry in gold.items():
        if qid not in hypotheses:
            missing.append(qid)
            continue
        if entry["ability"] == "event_ordering":
            lines = response_lines(hypotheses[qid]["response"])
            keys = [f"{qid}|eq|{l}|{i}" for l in range(len(lines)) for i in range(len(entry["rubric"]))]
            if any(key not in judged for key in keys):
                missing.append(qid)
                continue
            value = event_ordering_tau_norm(
                entry["rubric"], lines, lambda l, i: "yes" in judged[f"{qid}|eq|{l}|{i}"].lower()
            )
        else:
            keys = [f"{qid}|rubric|{i}" for i in range(len(entry["rubric"]))]
            if any(key not in judged for key in keys):
                missing.append(qid)
                continue
            value = sum(parse_score(judged[key]) for key in keys) / len(keys)
        per_ability[entry["ability"]].append(value)
    abilities = {ability: sum(values) / len(values) for ability, values in per_ability.items()}
    report = {
        "scored": sum(len(values) for values in per_ability.values()),
        "missing": len(missing),
        "overall": sum(abilities.values()) / len(abilities) if abilities else 0.0,
        "per_ability": {ability: {"score": abilities[ability], "n": len(per_ability[ability])}
                        for ability in ABILITIES if ability in abilities},
    }
    print(json.dumps(report, indent=2))
    if args.json_out:
        with open(args.json_out, "w") as handle:
            json.dump(report, handle, indent=2)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("prepare")
    p.add_argument("--beam", required=True, help="BEAM checkout")
    p.add_argument("--size", choices=["100K", "500K", "1M", "10M"], required=True)
    p.add_argument("--chats", help="comma-separated chat numbers (default: all)")
    p.add_argument("--jobs", required=True)
    p.add_argument("--gold", required=True)
    p = sub.add_parser("reader")
    p.add_argument("--beam", required=True)
    p.add_argument("--gold", required=True)
    p.add_argument("--jobs", required=True)
    p.add_argument("--context", choices=["retrieval", "full"], default="retrieval",
                   help="full: the whole chat as one prompt, as BEAM's long-context baseline (100K-1M)")
    p.add_argument("--ranked")
    p.add_argument("--top-k", type=int, default=5, help="retrieved turns, before the 29k-token cap (BEAM: 5)")
    p.add_argument("--out", required=True)
    p = sub.add_parser("judge")
    p.add_argument("--beam", required=True)
    p.add_argument("--gold", required=True)
    p.add_argument("--hypotheses", required=True)
    p.add_argument("--out", required=True)
    p = sub.add_parser("score")
    p.add_argument("--gold", required=True)
    p.add_argument("--hypotheses", required=True)
    p.add_argument("--judgements", required=True)
    p.add_argument("--json-out")
    args = parser.parse_args()
    {"prepare": prepare, "reader": reader, "judge": judge, "score": score}[args.command](args)


if __name__ == "__main__":
    main()
