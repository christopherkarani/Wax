#!/usr/bin/env python3
"""MemoryAgentBench for Wax: retrieval jobs, reader prompts and string-metric scoring.

Protocol follows the MemoryAgentBench code (github.com/HUST-AI-HYZ/MemoryAgentBench, MIT) and
its data (huggingface.co/datasets/ai-hyz/MemoryAgentBench):
- data: rows of a split filtered by metadata.source == sub-dataset, first max_test_samples rows
  (from configs/data_conf/**.yaml), one Wax store per row (context);
- chunks: chunk_text_into_sentences (nltk sentences packed up to 4,096 gpt-4o-mini tokens),
  each wrapped in the sub-dataset's memorize template, one doc per chunk;
- queries: the rag_agent query template; the retrieval query is the text after
  "Now Answer the Question:" or "Here is the conversation:", else the whole query (RAGSystem);
- reader: "Memory i:\\n<chunk>" for the top 10 chunks, then the query, with the benchmark's
  system message (RAGSystem.answer_query); `--context full` is the long_context_agent: every
  memorized chunk joined by newlines, then the query, truncated from the front as in
  _truncate_context_if_needed;
- metrics: eval_other_utils.post_process, averaged over questions and scaled by 100. The primary
  metric per sub-dataset is the one the MemoryAgentBench README maps to "accuracy".

Templates and dataset defaults are read from the MemoryAgentBench checkout with `ast` and a
line parser (never imported or run). LongMemEval and InfBench-Sum need an LLM judge and are not
supported yet (Wax's own LongMemEval harness is longmemeval_*.py).

Exact chunking needs `tiktoken` and `nltk` (punkt); reading the data needs `pyarrow`. Without
tiktoken/nltk, `prepare --approx-chunking` packs regex sentences by len(text) / 4 tokens.

Steps:
  prepare  --mab DIR --data DIR [--sub-datasets a,b | --suite all|ar|cr|ttl|lru] [--max-samples N]
           --jobs jobs.jsonl --gold gold.jsonl
  reader   --mab DIR --gold gold.jsonl --jobs jobs.jsonl [--context full | --ranked ranked.jsonl
           [--top-k 10]] --out reader.requests.jsonl
  score    --gold gold.jsonl --hypotheses reader.responses.jsonl [--entity2id entity2id.json]
           [--json-out metrics.json]
"""
import argparse
import ast
import glob
import json
import os
import re
import string
from collections import Counter, defaultdict

CHUNK_SIZE = 4096
RETRIEVE_NUM = 10
TIME_STAMP = "2025-01-01 00:00:00"
LONG_CONTEXT_BUFFER = 50000

# Sub-datasets with string metrics, grouped by competency as in the paper.
SUITES = {
    "ar": ["ruler_qa1_197K", "ruler_qa2_421K", "eventqa_65536", "eventqa_131072", "eventqa_full"],
    "cr": [f"factconsolidation_{hops}_{size}" for hops in ("sh", "mh") for size in ("6k", "32k", "64k", "262k")],
    "ttl": [
        "icl_banking77_5900shot_balance", "icl_clinic150_7050shot_balance", "icl_nlu_8296shot_balance",
        "icl_trec_coarse_6600shot_balance", "icl_trec_fine_6400shot_balance", "recsys_redial_full",
    ],
    "lru": ["detective_qa"],
}
SUITES["all"] = [name for suite in ("ar", "cr", "ttl", "lru") for name in SUITES[suite]]
UNSUPPORTED = ("longmemeval", "infbench_sum")


def load_jsonl(path: str) -> list:
    with open(path) as handle:
        return [json.loads(line) for line in handle if line.strip()]


# ---------------------------------------------------------------------------- checkout parsing

def mab_templates(mab_dir: str) -> tuple:
    """BASE_TEMPLATES and DATASET_MAPPING from utils/templates.py, parsed without executing it."""
    with open(os.path.join(mab_dir, "utils", "templates.py")) as handle:
        tree = ast.parse(handle.read())
    constants, found = {}, {}

    class Inline(ast.NodeTransformer):
        def visit_Name(self, node):
            if node.id in constants:
                return ast.copy_location(ast.Constant(constants[node.id]), node)
            raise SystemExit(f"templates.py: unknown name {node.id}")

    for node in tree.body:
        if not (isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)):
            continue
        name = node.targets[0].id
        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
            constants[name] = node.value.value
        elif name in ("BASE_TEMPLATES", "DATASET_MAPPING"):
            found[name] = ast.literal_eval(Inline().visit(node.value))
    missing = {"BASE_TEMPLATES", "DATASET_MAPPING"} - set(found)
    if missing:
        raise SystemExit(f"not found in {mab_dir}/utils/templates.py: {sorted(missing)}")
    return found["BASE_TEMPLATES"], found["DATASET_MAPPING"]


def template_family(sub_dataset: str, mapping: dict) -> str:
    for patterns, family in mapping.items():
        if all(pattern in sub_dataset for pattern in patterns):
            return family
    raise SystemExit(f"no template for {sub_dataset}")


def mab_configs(mab_dir: str) -> dict:
    """sub_dataset -> settings from configs/data_conf/**/*.yaml (flat `key: value` files)."""
    configs = {}
    for path in glob.glob(os.path.join(mab_dir, "configs", "data_conf", "**", "*.yaml"), recursive=True):
        settings = {}
        with open(path) as handle:
            for line in handle:
                match = re.match(r"^\s*([A-Za-z_]+)\s*:\s*(.*?)\s*(?:#.*)?$", line)
                if match:
                    settings[match[1]] = match[2].strip().strip("'\"")
        if settings.get("sub_dataset"):
            configs[settings["sub_dataset"]] = {
                "split": settings.get("dataset"),
                "max_test_samples": int(settings.get("max_test_samples") or 0) or None,
                "chunk_size": int(settings.get("chunk_size") or CHUNK_SIZE),
                "context_max_length": int(settings.get("context_max_length") or 0) or None,
            }
    return configs


# ---------------------------------------------------------------------------- data

def load_rows(data_dir: str) -> list:
    """All rows of the HF dataset's parquet files, with the split name from the file name."""
    try:
        import pyarrow.parquet as pq
    except ImportError:
        raise SystemExit("prepare needs pyarrow to read the MemoryAgentBench parquet files")
    paths = sorted(glob.glob(os.path.join(data_dir, "**", "*.parquet"), recursive=True))
    if not paths:
        raise SystemExit(f"no parquet files under {data_dir}")
    rows = []
    for path in paths:
        split = os.path.basename(path).split("-")[0]
        for row in pq.read_table(path).to_pylist():
            row["_split"] = split
            rows.append(row)
    return rows


def as_list(value) -> list:
    if isinstance(value, list):
        return value
    return [value] if value else []


class Chunker:
    """chunk_text_into_sentences, or an approximation without tiktoken/nltk."""

    def __init__(self, approx: bool):
        self.approx = approx
        if approx:
            return
        try:
            import nltk
            import tiktoken
        except ImportError:
            raise SystemExit("exact chunking needs tiktoken and nltk; pass --approx-chunking to approximate")
        nltk.download("punkt", quiet=True)
        nltk.download("punkt_tab", quiet=True)
        self.sentences = nltk.sent_tokenize
        encoding = tiktoken.encoding_for_model("gpt-4o-mini")
        self.count = lambda text: len(encoding.encode(text, allowed_special={"<|endoftext|>"}))

    def chunks(self, text: str, chunk_size: int) -> list:
        if self.approx:
            sentences = [s for s in re.split(r"(?<=[.!?])\s+", text) if s]
            count = lambda sentence: max(1, len(sentence) // 4)
        else:
            sentences, count = self.sentences(text), self.count
        chunks, current, current_tokens = [], [], 0
        for sentence in sentences:
            tokens = count(sentence)
            if current_tokens + tokens > chunk_size:
                chunks.append(" ".join(current))
                current, current_tokens = [sentence], tokens
            else:
                current.append(sentence)
                current_tokens += tokens
        if current:
            chunks.append(" ".join(current))
        return chunks


def qa_pairs(row: dict) -> list:
    """(question, answer, metadata) per question, as ConversationCreator._create_query_answer_pairs."""
    metadata = row.get("metadata") or {}
    questions, answers = as_list(row.get("questions")), as_list(row.get("answers"))
    fields = {key: value for key, value in row.items() if key not in ("context", "_split")}
    fields["source"] = metadata.get("source", "")
    for name in ("question_dates", "question_types", "question_ids", "previous_events", "qa_pair_ids", "demo"):
        fields[name] = as_list(metadata.get(name, []))

    def single(question, answer, index):
        values = dict(fields, question=question, answer=answer)
        for name in ("question_dates", "question_types", "question_ids", "previous_events", "qa_pair_ids"):
            value = fields.get(name) or metadata.get(name)
            if value is None:
                continue
            values[name] = value[index] if isinstance(value, list) and index < len(value) else value
        return question, answer, values

    if len(questions) > 1 and len(answers) > 1:
        return [single(q, a, i) for i, (q, a) in enumerate(zip(questions, answers))]
    return [single(questions[0] if questions else "", answers, 0)]


def retrieval_query(query: str) -> str:
    for marker in (r"Now Answer the Question:\s*(.*)", r"Here is the conversation:\s*(.*)"):
        match = re.search(marker, query, re.DOTALL)
        if match:
            return "".join(match.groups())
    return query


def prepare(args: argparse.Namespace) -> None:
    templates, mapping = mab_templates(args.mab)
    configs = mab_configs(args.mab)
    names = args.sub_datasets.split(",") if args.sub_datasets else SUITES[args.suite]
    for name in names:
        if any(prefix in name for prefix in UNSUPPORTED):
            raise SystemExit(f"{name} needs an LLM judge and is not supported yet")
    rows = load_rows(args.data)
    chunker = Chunker(args.approx_chunking)
    with open(args.jobs, "w") as jobs_out, open(args.gold, "w") as gold_out:
        for name in names:
            config = configs.get(name, {})
            family = template_family(name, mapping)
            memorize = templates[family]["memorize"]
            query_template = templates[family]["query"]["rag_agent"]
            full_template = templates[family]["query"]["long_context_agent"]
            matching = [row for row in rows if (row.get("metadata") or {}).get("source", "") == name]
            if config.get("split"):
                matching = [row for row in matching if row["_split"] == config["split"]] or matching
            limit = args.max_samples or config.get("max_test_samples")
            matching = matching[:limit] if limit else matching
            if not matching:
                raise SystemExit(f"no rows with metadata.source == {name}")
            chunk_size = args.chunk_size or config.get("chunk_size") or CHUNK_SIZE
            for row_index, row in enumerate(matching):
                stamp = {"time_stamp": TIME_STAMP} if "{time_stamp}" in memorize else {}
                docs = [
                    {"id": f"{name}-{row_index}-c{chunk_index}", "text": memorize.format(context=chunk, **stamp)}
                    for chunk_index, chunk in enumerate(chunker.chunks(row["context"], chunk_size))
                ]
                queries = []
                for q_index, (question, answer, values) in enumerate(qa_pairs(row)):
                    qid = f"{name}-{row_index}-q{q_index}"
                    query = query_template.format(**values)
                    queries.append({"qid": qid, "query": retrieval_query(query)})
                    gold_out.write(json.dumps({
                        "qid": qid, "sub_dataset": name, "row": row_index, "question": question,
                        "answer": answer, "query": query, "full_query": full_template.format(**values),
                        "system": templates[family]["system"],
                        "context_max_length": config.get("context_max_length"),
                    }) + "\n")
                jobs_out.write(json.dumps({"queries": queries, "docs": docs}) + "\n")
            print(f"{name}: {len(matching)} contexts, chunk size {chunk_size}")


# ---------------------------------------------------------------------------- reader

def token_counter():
    try:
        import tiktoken
        encoding = tiktoken.encoding_for_model("gpt-4o-mini")
        return (lambda text: encoding.encode(text, disallowed_special=())), encoding.decode
    except Exception:
        # Without tiktoken: 4 characters per token, so truncation keeps the same tail.
        return (lambda text: [text[i:i + 4] for i in range(0, len(text), 4)]), "".join


def truncate_front(text: str, limit: int, encode, decode) -> str:
    tokens = encode(text)
    return decode(tokens[-limit:]) if len(tokens) > limit else text


def reader(args: argparse.Namespace) -> None:
    gold = load_jsonl(args.gold)
    docs_by_row = {}
    for job in load_jsonl(args.jobs):
        first = job["docs"][0]["id"].rsplit("-c", 1)[0]
        docs_by_row[first] = job["docs"]
    ranked = {}
    if args.context != "full":
        if not args.ranked:
            raise SystemExit("reader needs --ranked or --context full")
        ranked = {line["qid"]: line["ranked"] for line in load_jsonl(args.ranked)}
    encode, decode = token_counter()
    with open(args.out, "w") as out:
        for item in gold:
            docs = docs_by_row[f"{item['sub_dataset']}-{item['row']}"]
            if args.context == "full":
                context = "\n".join(doc["text"] for doc in docs).strip()
                limit = args.max_context_tokens
                if item.get("context_max_length") and limit <= item["context_max_length"] + LONG_CONTEXT_BUFFER:
                    context = truncate_front(context, item["context_max_length"], encode, decode)
                context = truncate_front(context, limit, encode, decode)
                prompt = context + "\n" + item["full_query"]
            else:
                text_by_id = {doc["id"]: doc["text"] for doc in docs}
                hits = [text_by_id[doc_id] for doc_id in ranked.get(item["qid"], []) if doc_id in text_by_id]
                memories = "\n".join(f"Memory {i + 1}:\n{text}" for i, text in enumerate(hits[:args.top_k]))
                prompt = memories + "\n" + item["query"]
            out.write(json.dumps({"id": item["qid"], "system": item["system"], "prompt": prompt}) + "\n")


# ---------------------------------------------------------------------------- metrics

def normalize_answer(text: str) -> str:
    text = text.lower()
    text = "".join(char for char in text if char not in string.punctuation)
    text = re.sub(r"\b(a|an|the)\b", " ", text)
    return " ".join(text.split())


def f1_score(prediction: str, truth: str) -> float:
    prediction, truth = normalize_answer(prediction), normalize_answer(truth)
    if (prediction in {"yes", "no", "noanswer"} or truth in {"yes", "no", "noanswer"}) and prediction != truth:
        return 0.0
    common = Counter(prediction.split()) & Counter(truth.split())
    same = sum(common.values())
    if same == 0:
        return 0.0
    precision, recall = same / len(prediction.split()), same / len(truth.split())
    return 2 * precision * recall / (precision + recall)


def ground_truths(answers) -> list:
    if isinstance(answers, str):
        return [answers]
    if answers and isinstance(answers[0], list):
        return [truth for group in answers for truth in group]
    return answers


def string_metrics(prediction: str, answers) -> dict:
    truths = [str(truth) for truth in ground_truths(answers)]
    return {
        "exact_match": float(max(normalize_answer(prediction) == normalize_answer(t) for t in truths)),
        "f1": max(f1_score(prediction, t) for t in truths),
        "substring_exact_match": float(max(normalize_answer(t) in normalize_answer(prediction) for t in truths)),
    }


def parse_output(output: str, prefix: str = "Answer:"):
    for pattern in (re.compile(f"(?:{prefix})(.*)(?:\n|$)", flags=re.IGNORECASE), re.compile(r"(?:^)(.*)(?:\n|$)")):
        match = pattern.search(output)
        if match:
            return re.sub(f"^{re.escape(prefix)}", "", match[1].strip(), flags=re.IGNORECASE).strip()
    return None


def default_metrics(output: str, answers) -> dict:
    metrics = string_metrics(output, answers)
    parsed = parse_output(output)
    if parsed is not None:
        metrics = {name: max(value, string_metrics(parsed, answers)[name]) for name, value in metrics.items()}
    return metrics


def edit_distance(a: str, b: str) -> int:
    previous = list(range(len(b) + 1))
    for i, char_a in enumerate(a, 1):
        current = [i]
        for j, char_b in enumerate(b, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (char_a != char_b)))
        previous = current
    return previous[-1]


def clean_movie(text: str) -> str:
    text = re.sub(r"\([^()]*\)", "", text)
    return re.sub(r"\s+", " ", text).strip()


def recsys_metrics(output: str, answers, id_to_name: dict) -> dict:
    try:
        _, listing = output.split("1.", 1)
    except ValueError:
        listing = output.replace(",", "\n")
    items = [
        re.sub(r"\s+", " ", re.sub(r"^(?:\d+[\.\)、]?\s*[\-\—\–]?\s*)?", "", re.sub(r"\([^()]*\)", "", item.strip()))).strip()
        for item in listing.split("\n")
    ]
    candidates = list(set(id_to_name.values()))
    lowered = [candidate.lower() for candidate in candidates]
    predicted = []
    for item in items:
        distances = [edit_distance(item.lower(), candidate) for candidate in lowered]
        predicted.append(candidates[distances.index(min(distances))])
    truths = [id_to_name[int(str(movie_id).strip())] for movie_id in answers]
    return {
        f"recsys_recall@{k}": sum(movie in predicted[:k] for movie in truths) / len(truths) for k in (1, 5, 10)
    }


def question_metrics(name: str, output: str, answers, id_to_name) -> dict:
    """eval_other_utils.post_process for the supported sub-datasets."""
    if "icl" in name:
        parsed = parse_output(output) or ""
        metrics = string_metrics(parsed, answers)
        # Not in MemoryAgentBench: EM after dropping a leading "label:" (its README calls EM strict).
        metrics["label_exact_match"] = string_metrics(re.sub(r"^\s*label\s*:\s*", "", parsed, flags=re.I), answers)["exact_match"]
        return metrics
    if "eventqa" in name:
        metrics = string_metrics(parse_output(output) or "", answers)
        found = sum(str(element).lower() in output.lower() for element in answers) / len(answers)
        metrics["eventqa_recall"] = float(found == 1)
        return metrics
    if "ruler_niah" in name:
        return {"ruler_recall": sum(str(e).lower() in output.lower() for e in answers) / len(answers)}
    if "recsys" in name:
        if id_to_name is None:
            raise SystemExit("recsys needs --entity2id (entity2id.json from the MemoryAgentBench data)")
        return recsys_metrics(output, answers, id_to_name)
    return default_metrics(output, answers)


def primary_metric(name: str) -> str:
    if "recsys" in name:
        return "recsys_recall@5"
    if "ruler_niah" in name:
        return "ruler_recall"
    if "icl" in name or "detective" in name:
        return "exact_match"
    return "substring_exact_match"


def score(args: argparse.Namespace) -> None:
    gold = load_jsonl(args.gold)
    responses = {line["id"]: line for line in load_jsonl(args.hypotheses)}
    id_to_name = None
    if args.entity2id:
        with open(args.entity2id) as handle:
            id_to_name = {entity_id: clean_movie(re.sub(r"[_\->]", " ", name.split("/")[-1]))
                          for name, entity_id in json.load(handle).items()}
    per_dataset = defaultdict(lambda: defaultdict(list))
    missing = 0
    for item in gold:
        response = responses.get(item["qid"])
        if response is None or response.get("error"):
            missing += 1
            output = ""
        else:
            output = response.get("response") or ""
        for metric, value in question_metrics(item["sub_dataset"], output, item["answer"], id_to_name).items():
            per_dataset[item["sub_dataset"]][metric].append(value)
        per_dataset[item["sub_dataset"]]["input_tokens"].append((response or {}).get("input_tokens", 0))
    report = {"sub_datasets": {}, "competencies": {}, "missing_responses": missing}
    for name, metrics in per_dataset.items():
        averaged = {
            metric: sum(values) / len(values) * (1 if metric == "input_tokens" else 100)
            for metric, values in metrics.items()
        }
        averaged["questions"] = len(metrics["input_tokens"])
        averaged["primary"] = averaged[primary_metric(name)]
        averaged["primary_metric"] = primary_metric(name)
        report["sub_datasets"][name] = averaged
    for suite in ("ar", "cr", "ttl", "lru"):
        present = [report["sub_datasets"][name]["primary"] for name in SUITES[suite] if name in report["sub_datasets"]]
        if present:
            report["competencies"][suite] = sum(present) / len(present)
    for name, averaged in sorted(report["sub_datasets"].items()):
        print(f"{name:40s} {averaged['primary_metric']:22s} {averaged['primary']:6.1f}  (n={averaged['questions']})")
    for suite, value in report["competencies"].items():
        print(f"{suite.upper():40s} {'mean of primary':22s} {value:6.1f}")
    if missing:
        print(f"missing or failed responses: {missing} (scored as empty)")
    if args.json_out:
        with open(args.json_out, "w") as handle:
            json.dump(report, handle, indent=2)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    steps = parser.add_subparsers(dest="step", required=True)

    p = steps.add_parser("prepare")
    p.add_argument("--mab", required=True, help="MemoryAgentBench checkout (templates, data configs)")
    p.add_argument("--data", required=True, help="directory with the HF dataset's parquet files")
    p.add_argument("--sub-datasets", default="", help="comma-separated metadata.source values")
    p.add_argument("--suite", choices=sorted(SUITES), default="all")
    p.add_argument("--max-samples", type=int, default=0, help="contexts per sub-dataset (default: its config)")
    p.add_argument("--chunk-size", type=int, default=0, help="tokens per chunk (default: its config, 4096)")
    p.add_argument("--approx-chunking", action="store_true")
    p.add_argument("--jobs", required=True)
    p.add_argument("--gold", required=True)
    p.set_defaults(func=prepare)

    r = steps.add_parser("reader")
    r.add_argument("--gold", required=True)
    r.add_argument("--jobs", required=True)
    r.add_argument("--ranked")
    r.add_argument("--top-k", type=int, default=RETRIEVE_NUM)
    r.add_argument("--context", choices=["retrieved", "full"], default="retrieved")
    r.add_argument("--max-context-tokens", type=int, default=200000,
                   help="long-context input limit (MemoryAgentBench's Claude config: 200,000)")
    r.add_argument("--out", required=True)
    r.set_defaults(func=reader)

    s = steps.add_parser("score")
    s.add_argument("--gold", required=True)
    s.add_argument("--hypotheses", required=True)
    s.add_argument("--entity2id")
    s.add_argument("--json-out")
    s.set_defaults(func=score)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
