#!/usr/bin/env python3
"""Answer from a small token budget: score sentences, pack the best ones, build reader prompts.

Turns a retrieval ranking into a prompt that never exceeds `--budget` tokens (characters / 4 of
the full reader prompt, as the reports count them). Uses the readers and judges of locomo.py and
longmemeval_qa.py, so the results compare with their rows.

Steps:
  candidates --bench locomo --data locomo10.json --gold locomo.gold.jsonl --ranked ranked.jsonl
             --top-k 60 --out candidates.jsonl
             --bench longmemeval --data longmemeval_s_cleaned.json --ranked ranked.jsonl --top-k 10
  score      --candidates candidates.jsonl --model DIR --view {turn,pair,joined,embedding} --out scores.jsonl
             (OpenProvence, loaded into stock ModernBERT: no remote code; or a BERT cross-encoder)
  coverage   --candidates ... [--scores ...] --budget 750     evidence kept, no model calls
  reader     --candidates ... [--scores ...] --budget 750 --out reader.requests.jsonl
  no-answer  --data locomo10.json --kind {other-people,adversarial} --jobs jobs.jsonl --gold gold.jsonl
             LoCoMo questions whose answer isn't stored: asked of a conversation between other people,
             or category 5 (never said, but about the same people)
  silence    --answerable scores.jsonl --unanswerable scores.jsonl --candidates ... --unanswerable-candidates ...
             how often a relevance cutoff adds nothing, with the cutoff chosen on the dev split

Settings are chosen on the dev split only (LoCoMo conversations 0-2; LongMemEval questions whose
id hashes to 0-2 of 10) and reported on the rest as well as on all questions.
"""
import argparse
import hashlib
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import locomo  # noqa: E402
import longmemeval_qa  # noqa: E402

DEV_CONVERSATIONS = {0, 1, 2}
SENTENCE_END = re.compile(r"(?<=[.!?…])[\"'”’)\]*]*\s+(?=\S)|\n+")
WORD = re.compile(r"[a-z0-9]+")
STOPWORDS = set(
    "a an and are as at be been but by did do does for from had has have he her his i in is it its of on or "
    "she that the their they this to was were what when where which who will with you your".split()
)


def load_jsonl(path: str) -> list:
    with open(path) as handle:
        return [json.loads(line) for line in handle]


def split_sentences(text: str) -> list:
    """Sentences and list lines, in order. Short fragments join the next one ("1." or "Hi!")."""
    pieces, start = [], 0
    for match in SENTENCE_END.finditer(text):
        pieces.append(text[start:match.end()].strip())
        start = match.end()
    pieces.append(text[start:].strip())
    sentences, carry = [], ""
    for piece in pieces:
        if not piece:
            continue
        carry = f"{carry} {piece}".strip()
        if len(carry) >= 12:
            sentences.append(carry)
            carry = ""
    if carry:
        if sentences:
            sentences[-1] += " " + carry
        else:
            sentences.append(carry)
    return sentences


# --- candidates -------------------------------------------------------------------------------


def locomo_candidates(args: argparse.Namespace) -> list:
    with open(args.data) as handle:
        turns_by_conv = [locomo.conversation_turns(sample) for sample in json.load(handle)]
    ranked = {entry["qid"]: entry["ranked"] for entry in load_jsonl(args.ranked)}
    rows = []
    for entry in load_jsonl(args.gold):
        turns = turns_by_conv[entry["conv"]]
        rank = {turn_id: index for index, turn_id in enumerate(ranked[entry["qid"]][: args.top_k])}
        docs = []
        for position, turn in enumerate(turns):
            if turn["id"] not in rank:
                continue
            previous = turns[position - 1] if position and turns[position - 1]["date"] == turn["date"] else None
            docs.append({
                "id": turn["id"], "rank": rank[turn["id"]], "group": turn["date"].split(" on ")[-1].replace(",", ""),
                "speaker": turn["speaker"], "sentences": split_sentences(turn["text"]),
                "before": f"{previous['speaker']}: {previous['text']}" if previous else "",
            })
        rows.append({
            "qid": entry["qid"], "bench": "locomo", "dev": entry["conv"] in DEV_CONVERSATIONS,
            "question": entry["question"], "answer": entry["answer"], "type": str(entry["category"]),
            "evidence": entry["evidence"], "docs": docs,
        })
    return rows


def longmemeval_candidates(args: argparse.Namespace) -> list:
    with open(args.data) as handle:
        questions = json.load(handle)
    ranked = {entry["qid"]: entry["ranked"] for entry in load_jsonl(args.ranked)}
    rows = []
    for question in questions:
        qid = question["question_id"]
        sessions = {
            session_id: (date, session) for session_id, date, session in zip(
                question["haystack_session_ids"], question["haystack_dates"], question["haystack_sessions"])
        }
        order = []
        for doc_id in ranked[qid]:
            session_id = doc_id.replace("noans_", "answer_")
            if session_id in sessions and session_id not in order:
                order.append(session_id)
        order = order[: args.top_k]
        docs, evidence = [], []
        for session_id in sorted(order, key=lambda item: sessions[item][0]):
            date, session = sessions[session_id]
            for position, turn in enumerate(session):
                doc_id = f"{session_id}#{position}"
                if turn.get("has_answer"):
                    evidence.append(doc_id)
                previous = session[position - 1] if position else None
                docs.append({
                    "id": doc_id, "rank": order.index(session_id), "group": date, "speaker": turn["role"],
                    "sentences": split_sentences(turn["content"]),
                    "before": f"{previous['role']}: {previous['content'][-600:]}" if previous else "",
                })
        for session_id, (_, session) in sessions.items():
            if session_id not in order:
                evidence.extend(f"{session_id}#{i}" for i, turn in enumerate(session) if turn.get("has_answer"))
        rows.append({
            "qid": qid, "bench": "longmemeval", "dev": int(hashlib.sha256(qid.encode()).hexdigest(), 16) % 10 < 3,
            "question": question["question"], "answer": str(question["answer"]), "date": question["question_date"],
            "type": "abstention" if "_abs" in qid else question["question_type"], "evidence": evidence, "docs": docs,
        })
    return rows


def candidates(args: argparse.Namespace) -> None:
    rows = locomo_candidates(args) if args.bench == "locomo" else longmemeval_candidates(args)
    with open(args.out, "w") as out:
        for row in rows:
            out.write(json.dumps(row) + "\n")


# --- scoring ----------------------------------------------------------------------------------


class Pruner:
    """OpenProvence (ModernBERT + ranking head + per-token keep/drop head) or, for a BERT
    cross-encoder directory, one relevance score per sentence."""

    def __init__(self, path: str, device: str):
        import torch
        from safetensors.torch import load_file
        from tokenizers import Tokenizer
        from transformers import AutoConfig, AutoModelForSequenceClassification

        self.torch, self.device = torch, device
        self.tokenizer = Tokenizer.from_file(f"{path}/tokenizer.json")
        self.tokenizer.no_padding()
        self.tokenizer.no_truncation()
        weights = load_file(f"{path}/model.safetensors")
        self.provence = "pruning_head.classifier.weight" in weights
        if self.provence:
            from transformers import ModernBertConfig, ModernBertForSequenceClassification

            raw = json.load(open(f"{path}/config.json"))["base_model_config"]
            raw = {key: value for key, value in raw.items() if key not in ("auto_map", "architectures", "model_type")}
            raw["num_labels"] = 1
            config = ModernBertConfig(**raw)
            config._attn_implementation = "sdpa"
            self.model = ModernBertForSequenceClassification(config)
            state = {key[len("ranking_model."):]: value for key, value in weights.items() if key.startswith("ranking_model.")}
            missing, unexpected = self.model.load_state_dict(state, strict=False)
            if missing or unexpected:
                raise SystemExit(f"weights do not match: missing {missing}, unexpected {unexpected}")
            self.keep = torch.nn.Linear(config.hidden_size, 2)
            self.keep.load_state_dict({
                "weight": weights["pruning_head.classifier.weight"], "bias": weights["pruning_head.classifier.bias"]})
            self.keep.float().to(device).eval()
            # The pruning layer reads the last layer's output before the final norm.
            self.captured = None
            self.model.model.final_norm.register_forward_pre_hook(self._capture)
            self.cls, self.sep, self.pad = 1, 2, config.pad_token_id
        else:
            config = AutoConfig.from_pretrained(path)
            self.model = AutoModelForSequenceClassification.from_pretrained(path)
            self.cls, self.sep = self.tokenizer.token_to_id("[CLS]"), self.tokenizer.token_to_id("[SEP]")
            self.pad = config.pad_token_id
        self.model.float().to(device).eval()

    def _capture(self, _module, inputs):
        self.captured = inputs[0]

    def ids(self, text: str) -> list:
        return self.tokenizer.encode(text, add_special_tokens=False).ids

    def run(self, rows: list, batch_tokens: int = 16384) -> list:
        """rows: [(question ids, context ids, [(start, end)] spans in the context)]
        -> [(rank score 0-1, [span keep scores])]"""
        torch = self.torch
        results = [None] * len(rows)
        built = []
        for index, (question, context, spans) in enumerate(rows):
            if self.provence:
                ids = [self.cls, *question, self.sep, self.cls, *context, self.sep]
                offset = len(question) + 3
                types = None
            else:
                ids = [self.cls, *question, self.sep, *context, self.sep]
                offset = len(question) + 2
                types = [0] * offset + [1] * (len(context) + 1)
            built.append((index, ids, types, offset, spans))
        built.sort(key=lambda row: len(row[1]))
        start = 0
        while start < len(built):
            end = start + 1
            while end < len(built) and len(built[end][1]) * (end - start + 1) <= batch_tokens:
                end += 1
            batch = built[start:end]
            width = len(batch[-1][1])
            ids = torch.tensor([row[1] + [self.pad] * (width - len(row[1])) for row in batch], device=self.device)
            mask = torch.tensor([[1] * len(row[1]) + [0] * (width - len(row[1])) for row in batch], device=self.device)
            extra = {}
            if not self.provence:
                extra["token_type_ids"] = torch.tensor(
                    [row[2] + [0] * (width - len(row[2])) for row in batch], device=self.device)
            with torch.no_grad():
                ranks = torch.sigmoid(self.model(input_ids=ids, attention_mask=mask, **extra).logits[:, 0]).tolist()
                keep = self.keep(self.captured).softmax(-1)[..., 1].cpu() if self.provence else None
            for number, (index, _, _, offset, spans) in enumerate(batch):
                scores = [
                    float(keep[number, offset + a: offset + b].mean()) if b > a else 0.0 for a, b in spans
                ] if self.provence else []
                results[index] = (ranks[number], scores)
            start = end
        return results


def embed_scores(args: argparse.Namespace) -> None:
    """The score file with e5 cosines: "rank" is the turn's, "keep" each sentence's."""
    import torch
    from tokenizers import Tokenizer
    from transformers import AutoModel

    tokenizer = Tokenizer.from_file(f"{args.model}/tokenizer.json")
    tokenizer.enable_truncation(args.max_length)
    tokenizer.enable_padding()
    model = AutoModel.from_pretrained(args.model).float().to(args.device).eval()

    def embed(texts: list) -> dict:
        texts = sorted(set(texts), key=len)
        vectors = {}
        for start in range(0, len(texts), 256):
            batch = texts[start:start + 256]
            encoded = tokenizer.encode_batch(batch)
            ids = torch.tensor([item.ids for item in encoded], device=args.device)
            mask = torch.tensor([item.attention_mask for item in encoded], device=args.device)
            with torch.no_grad():
                hidden = model(input_ids=ids, attention_mask=mask).last_hidden_state
            pooled = (hidden * mask[..., None]).sum(1) / mask.sum(1, keepdim=True)
            pooled = torch.nn.functional.normalize(pooled, dim=-1).cpu()
            vectors.update(zip(batch, pooled))
        return vectors

    rows = load_jsonl(args.candidates)
    turns = {f"passage: {doc['speaker']}: {' '.join(doc['sentences'])}" for row in rows for doc in row["docs"]}
    sentences = {f"passage: {doc['speaker']}: {text}" for row in rows for doc in row["docs"] for text in doc["sentences"]}
    vectors = embed([*turns, *sentences, *(f"query: {row['question']}" for row in rows)])
    with open(args.out, "w") as out:
        for row in rows:
            query = vectors[f"query: {row['question']}"]

            def cosine(text: str) -> float:
                return round(float(query @ vectors[f"passage: {text}"]), 5)

            out.write(json.dumps({"qid": row["qid"], "docs": {doc["id"]: {
                "rank": cosine(f"{doc['speaker']}: {' '.join(doc['sentences'])}"),
                "keep": [cosine(f"{doc['speaker']}: {text}") for text in doc["sentences"]],
            } for doc in row["docs"]}}) + "\n")


def score(args: argparse.Namespace) -> None:
    """Writes {"qid", "docs": {id: {"rank": reranker score, "keep": [score per sentence]}}}."""
    if args.view == "embedding":
        embed_scores(args)
        return
    pruner = Pruner(args.model, args.device)
    limit = args.max_length
    with open(args.out, "w") as out:
        for number, row in enumerate(load_jsonl(args.candidates)):
            question = pruner.ids(row["question"])[:128]
            room = limit - len(question) - 4
            requests, owners = [], []  # owners: per request [(doc id, sentence index)] per span
            for doc in (row["docs"] if args.view != "joined" else []):
                sentences = [pruner.ids(sentence + " ") for sentence in doc["sentences"]]
                head = pruner.ids(f"{doc['speaker']}: ")
                if args.view == "pair" and doc["before"]:
                    head = pruner.ids(doc["before"] + "\n")[-160:] + head
                if not pruner.provence:
                    for index, tokens in enumerate(sentences):
                        requests.append((question, (head + tokens)[:room], []))
                        owners.append([(doc["id"], index)])
                    requests.append((question, (head + sum(sentences, []))[:room], []))
                    owners.append([(doc["id"], -1)])
                    continue
                context, spans, owner = list(head), [], []
                for index, tokens in enumerate(sentences):
                    tokens = tokens[: room - len(head)]
                    if len(context) + len(tokens) > room:
                        requests.append((question, context, spans))
                        owners.append(owner)
                        context, spans, owner = list(head), [], []
                    spans.append((len(context), len(context) + len(tokens)))
                    owner.append((doc["id"], index))
                    context += tokens
                requests.append((question, context, spans))
                owners.append(owner)
            if args.view == "joined":
                context, spans, owner = [], [], []
                for doc in row["docs"]:
                    head = pruner.ids(f"\n{doc['speaker']}: ")
                    for index, sentence in enumerate(doc["sentences"]):
                        tokens = ((head if index == 0 else []) + pruner.ids(sentence + " "))[:room]
                        if len(context) + len(tokens) > room:
                            requests.append((question, context, spans))
                            owners.append(owner)
                            context, spans, owner = [], [], []
                        spans.append((len(context), len(context) + len(tokens)))
                        owner.append((doc["id"], index))
                        context += tokens
                requests.append((question, context, spans))
                owners.append(owner)
            docs = {doc["id"]: {"rank": 0.0, "keep": [0.0] * len(doc["sentences"])} for doc in row["docs"]}
            for (rank, keeps), owner in zip(pruner.run(requests), owners):
                if not pruner.provence:
                    doc_id, index = owner[0]
                    if index < 0:
                        docs[doc_id]["rank"] = rank
                    else:
                        docs[doc_id]["keep"][index] = rank
                    continue
                for (doc_id, index), keep in zip(owner, keeps):
                    docs[doc_id]["keep"][index] = round(keep, 5)
                    docs[doc_id]["rank"] = max(docs[doc_id]["rank"], round(rank, 6))
            out.write(json.dumps({"qid": row["qid"], "docs": docs}) + "\n")
            if number % 100 == 99:
                print(f"{number + 1} scored", file=sys.stderr)


# --- packing ----------------------------------------------------------------------------------


def prompt_parts(row: dict) -> tuple:
    if row["bench"] == "locomo":
        return locomo.READER_SYSTEM, lambda context: locomo.READER_PROMPT.format(question=row["question"], context=context)
    return None, lambda context: longmemeval_qa.COT_TEMPLATE.format(context, row["date"], row["question"])


def render(row: dict, kept: dict) -> str:
    """Kept sentences in time order: one date line per day, one line per turn, "…" for a gap."""
    lines, group = [], None
    for doc in row["docs"]:
        indices = sorted(kept.get(doc["id"], ()))
        if not indices:
            continue
        if doc["group"] != group:
            group = doc["group"]
            lines.append(f"[{group}]")
        text, last = "", -1
        for index in indices:
            text += (" … " if last >= 0 and index > last + 1 else " ") + doc["sentences"][index]
            last = index
        lines.append(f"{doc['speaker']}:{text}")
    return "\n".join(lines)


def order_docs(row: dict, scores: dict, order: str, rrf_k: int) -> list:
    docs = sorted(row["docs"], key=lambda doc: doc["rank"])
    if order == "retrieval" or not scores:
        return docs
    by_model = sorted(docs, key=lambda doc: -scores[doc["id"]]["rank"])
    if order == "keep":
        by_model = sorted(docs, key=lambda doc: -max(scores[doc["id"]]["keep"]))
    if order in ("model", "keep"):
        return by_model
    model_rank = {doc["id"]: index for index, doc in enumerate(by_model)}
    return sorted(docs, key=lambda doc: -(1 / (rrf_k + doc["rank"] + 1) + 1 / (rrf_k + model_rank[doc["id"]] + 1)))


def pack(row: dict, scores: dict, args: argparse.Namespace) -> tuple:
    """The fullest context that fits the budget. Selection estimates each turn's cost slightly
    high, so the room left over is offered again; the rendered prompt is what gets measured."""
    system, build = prompt_parts(row)
    overhead = len(system) if system and args.count_system else 0
    limit, best = args.budget * 4, None
    for _ in range(4):
        kept = select(row, scores, args, len(build("")) + overhead, limit)
        prompt = build(render(row, kept))
        spare = args.budget * 4 - len(prompt) - overhead
        if spare < 0:
            break
        best = (kept, prompt, system, (len(prompt) + overhead) / 4)
        if spare < 40:
            break
        limit += spare
    if best is None:
        raise SystemExit(f"{row['qid']}: does not fit the budget of {args.budget} tokens")
    return best


def select(row: dict, scores: dict, args: argparse.Namespace, size: int, limit: int) -> dict:
    """Adds turns in rank order, each cut to its sentences at or above the threshold, while the
    whole prompt fits. The first `--whole` turns stay whole and every turn keeps its best sentence
    if that reaches `--floor`. Leftover room goes to the dropped sentences of the turns kept."""
    if args.order == "density":
        return select_by_density(row, scores, args, size, limit)
    kept, groups = {}, set()

    def cost(doc: dict, indices: list) -> int:
        header = 0 if doc["group"] in groups else len(doc["group"]) + 3
        return header + len(doc["speaker"]) + 2 + sum(len(doc["sentences"][i]) + 3 for i in indices)

    ordered = order_docs(row, scores, args.order, args.rrf_k)
    for position, doc in enumerate(ordered):
        everything = list(range(len(doc["sentences"])))
        if not everything:
            continue
        indices = everything
        if scores and position >= args.whole:
            keep = scores[doc["id"]]["keep"]
            indices = [i for i in everything if keep[i] >= args.threshold]
            if not indices:
                best = max(everything, key=lambda i: keep[i])
                indices = [best] if keep[best] >= args.floor else []
        if not indices:
            continue
        needed = cost(doc, indices)
        if size + needed > limit:
            if not scores:
                continue
            # Too long for the room left: its best sentences that still fit.
            chosen = []
            for index in sorted(indices, key=lambda i: -scores[doc["id"]]["keep"][i]):
                if size + cost(doc, chosen + [index]) <= limit:
                    chosen.append(index)
            if not chosen:
                continue
            indices, needed = chosen, cost(doc, chosen)
        kept[doc["id"]] = set(indices)
        groups.add(doc["group"])
        size += needed
    if scores and args.refill:
        for doc in ordered:
            if doc["id"] not in kept:
                continue
            for index in range(len(doc["sentences"])):
                extra = len(doc["sentences"][index]) + 3
                if index not in kept[doc["id"]] and size + extra <= limit:
                    kept[doc["id"]].add(index)
                    size += extra
    return kept


def select_by_density(row: dict, scores: dict, args: argparse.Namespace, size: int, limit: int) -> dict:
    """The best sentences of any turn: highest score / characters^density first, where the first
    sentence of a turn or day also pays for its speaker or date."""
    kept, groups = {}, set()
    queue = []
    for doc in row["docs"]:
        for index, sentence in enumerate(doc["sentences"]):
            value = scores[doc["id"]]["keep"][index]
            queue.append((value / (len(sentence) + 3) ** args.density, doc["id"], index, len(sentence) + 3))
    docs = {doc["id"]: doc for doc in row["docs"]}
    for value, doc_id, index, length in sorted(queue, reverse=True):
        doc = docs[doc_id]
        cost = length
        if doc_id not in kept:
            cost += len(doc["speaker"]) + 2 + (0 if doc["group"] in groups else len(doc["group"]) + 3)
        if size + cost > limit:
            continue
        kept.setdefault(doc_id, set()).add(index)
        groups.add(doc["group"])
        size += cost
    return kept


def content_words(text: str) -> set:
    return {word for word in WORD.findall(text.lower()) if word not in STOPWORDS}


def load_scores(path: str) -> dict:
    return {entry["qid"]: entry["docs"] for entry in load_jsonl(path)} if path else {}


def in_split(row: dict, split: str) -> bool:
    return split == "all" or row["dev"] == (split == "dev")


def measure(rows: list, scores: dict, args: argparse.Namespace) -> dict:
    totals = defaultdict(float)
    tokens_seen = []
    by_type = defaultdict(list)
    for row in rows:
        kept, _, _, tokens = pack(row, scores.get(row["qid"], {}), args)
        tokens_seen.append(tokens)
        docs = {doc["id"]: doc for doc in row["docs"]}
        text = " ".join(docs[i]["sentences"][s] for i, chosen in kept.items() for s in chosen)
        text += " " + " ".join(docs[i]["group"] + " " + docs[i]["speaker"] for i in kept)
        if row["evidence"]:
            totals["evidence_questions"] += 1
            everything = all(doc_id in kept for doc_id in row["evidence"])
            totals["all_evidence"] += everything
            by_type[row["type"]].append(everything)
            sizes = [(sum(map(len, docs[i]["sentences"])) if i in docs else 100,
                      sum(len(docs[i]["sentences"][s]) for s in kept.get(i, ())) if i in docs else 0) for i in row["evidence"]]
            totals["evidence_text"] += sum(b for _, b in sizes) / max(1, sum(a for a, _ in sizes))
        words = content_words(row["answer"])
        if words:
            totals["answer_questions"] += 1
            totals["answer_words"] += len(words & content_words(text)) / len(words)
        totals["turns"] += len(kept)
    tokens_seen.sort()
    return {
        "all_evidence": round(totals["all_evidence"] / totals["evidence_questions"], 4),
        "evidence_text": round(totals["evidence_text"] / totals["evidence_questions"], 4),
        "answer_words": round(totals["answer_words"] / totals["answer_questions"], 4),
        "turns": round(totals["turns"] / len(rows), 1),
        "median_tokens": round(tokens_seen[len(tokens_seen) // 2]), "max_tokens": round(tokens_seen[-1]),
        "all_evidence_by_type": {key: round(sum(v) / len(v), 3) for key, v in sorted(by_type.items())},
    }


def coverage(args: argparse.Namespace) -> None:
    rows = [row for row in load_jsonl(args.candidates) if in_split(row, args.split)]
    print(json.dumps(measure(rows, load_scores(args.scores), args)))


def sweep(args: argparse.Namespace) -> None:
    """Every setting on the dev split, best first by the mean of evidence kept and answer words."""
    rows = [row for row in load_jsonl(args.candidates) if row["dev"]]
    results = []
    for path in [None, *args.score_files]:
        scores = load_scores(path)
        for order in ["retrieval", "model", "keep", "rrf"] if path else ["retrieval"]:
            for whole in [0, 3, 8] if path else [0]:
                for threshold in [0.02, 0.05, 0.1, 0.2, 0.4] if path else [0.0]:
                    for floor in [0.0, threshold] if path else [0.0]:
                        args.order, args.whole, args.threshold, args.floor = order, whole, threshold, floor
                        args.refill = True
                        result = measure(rows, scores, args)
                        name = f"{Path(path).stem if path else 'none'} {order} whole={whole} t={threshold} floor={floor}"
                        results.append((result["all_evidence"] + result["evidence_text"] + result["answer_words"], name, result))
    results.sort(key=lambda item: -item[0])
    for total, name, result in results[: args.show] + [item for item in results if item[1].startswith("none")]:
        print(f"{total / 3:.4f} {name} {json.dumps(result)}")


def reader(args: argparse.Namespace) -> None:
    scores = load_scores(args.scores)
    with open(args.out, "w") as out:
        for row in load_jsonl(args.candidates):
            if not in_split(row, args.split):
                continue
            _, prompt, system, _ = pack(row, scores.get(row["qid"], {}), args)
            request = {"id": row["qid"], "prompt": prompt}
            if system:
                request["system"] = system
            out.write(json.dumps(request) + "\n")


def no_answer(args: argparse.Namespace) -> None:
    """Jobs for `wax-bench retrieve` and a gold file for `candidates`."""
    with open(args.data) as handle:
        samples = json.load(handle)
    with open(args.jobs, "w") as jobs, open(args.gold, "w") as gold:
        for index, sample in enumerate(samples):
            # Neighbours stay inside their split, so dev questions never meet a test conversation.
            split = sorted(i for i in range(len(samples)) if (i in DEV_CONVERSATIONS) == (index in DEV_CONVERSATIONS))
            source = index if args.kind == "adversarial" else split[(split.index(index) + 1) % len(split)]
            queries = []
            for number, qa in enumerate(samples[source]["qa"]):
                if (qa["category"] == 5) != (args.kind == "adversarial"):
                    continue
                qid = f"conv{source}_q{number}_in{index}"
                queries.append({"qid": qid, "query": qa["question"]})
                gold.write(json.dumps({"qid": qid, "conv": index, "category": qa["category"], "question": qa["question"],
                                       "answer": "", "evidence": []}) + "\n")
            docs = [{"id": turn["id"], "text": f"{turn['speaker']}: {turn['text']}",
                     "observed_at": locomo.observed_date(turn["date"])} for turn in locomo.conversation_turns(sample)]
            jobs.write(json.dumps({"queries": queries, "docs": docs}) + "\n")


def relevance(docs: dict) -> dict:
    """One number per question for how well its best memories match, several ways."""
    ranks = sorted((doc["rank"] for doc in docs.values()), reverse=True) + [0.0] * 3
    keeps = sorted((max(doc["keep"], default=0.0) for doc in docs.values()), reverse=True) + [0.0]
    return {"best turn": ranks[0], "best sentence": keeps[0], "best of both": max(ranks[0], keeps[0]),
            "third turn": ranks[2], "mean of 3 turns": sum(ranks[:3]) / 3}


def silence(args: argparse.Namespace) -> None:
    def rows(scores: str, candidates_path: str) -> list:
        info = {row["qid"]: row for row in load_jsonl(candidates_path)}
        return [(info[entry["qid"]], relevance(entry["docs"])) for entry in load_jsonl(scores)]

    answerable, unanswerable = rows(args.answerable, args.candidates), rows(args.unanswerable, args.unanswerable_candidates)
    # LongMemEval's abstention questions sit in the answerable file; they belong to neither side here.
    answerable = [item for item in answerable if item[0]["type"] != "abstention"]
    for signal in answerable[0][1]:
        dev = sorted(value[signal] for row, value in answerable if row["dev"])
        cutoff = dev[int(len(dev) * args.miss)]
        report = {"signal": signal, "cutoff": cutoff}
        for split in ("dev", "test"):
            yes = [value[signal] < cutoff for row, value in answerable if in_split(row, split)]
            no = [value[signal] < cutoff for row, value in unanswerable if in_split(row, split)]
            report[split] = {"silent_on_answerable": round(sum(yes) / len(yes), 4), "n": len(yes),
                             "silent_on_unanswerable": round(sum(no) / len(no), 4), "n_unanswerable": len(no)}
        print(json.dumps(report))


def add_packing(p: argparse.ArgumentParser) -> None:
    p.add_argument("--candidates", required=True)
    p.add_argument("--budget", type=int, required=True, help="tokens (characters / 4) of the whole reader prompt")
    p.add_argument("--count-system", action="store_true", help="count the system prompt toward the budget too")
    p.add_argument("--rrf-k", type=int, default=10)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("candidates")
    p.add_argument("--bench", choices=["locomo", "longmemeval"], required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--gold", help="locomo only")
    p.add_argument("--ranked", required=True)
    p.add_argument("--top-k", type=int, required=True, help="turns (locomo) or sessions (longmemeval)")
    p.add_argument("--out", required=True)
    p = sub.add_parser("score")
    p.add_argument("--candidates", required=True)
    p.add_argument("--model", required=True, help="directory with model.safetensors, config.json, tokenizer.json")
    p.add_argument("--view", choices=["turn", "pair", "joined", "embedding"], default="turn",
                   help="score each turn alone, after the turn before it, or all turns as one text; "
                        "embedding: cosines from an e5 model")
    p.add_argument("--max-length", type=int, default=512)
    p.add_argument("--device", default="cpu")
    p.add_argument("--out", required=True)
    for name in ("coverage", "reader"):
        p = sub.add_parser(name)
        add_packing(p)
        p.add_argument("--scores")
        p.add_argument("--split", choices=["all", "dev", "test"], default="all")
        p.add_argument("--order", choices=["retrieval", "model", "keep", "rrf", "density"], default="retrieval")
        p.add_argument("--density", type=float, default=0.5, help="with --order density: how much length counts against a sentence")
        p.add_argument("--whole", type=int, default=0)
        p.add_argument("--threshold", type=float, default=0.1)
        p.add_argument("--floor", type=float, default=0.0)
        p.add_argument("--refill", action="store_true")
        if name == "reader":
            p.add_argument("--out", required=True)
    p = sub.add_parser("no-answer")
    p.add_argument("--data", required=True)
    p.add_argument("--kind", choices=["other-people", "adversarial"], required=True)
    p.add_argument("--jobs", required=True)
    p.add_argument("--gold", required=True)
    p = sub.add_parser("silence")
    for flag in ("--answerable", "--candidates", "--unanswerable", "--unanswerable-candidates"):
        p.add_argument(flag, required=True)
    p.add_argument("--miss", type=float, default=0.01, help="share of answerable dev questions the cutoff may silence")
    p = sub.add_parser("sweep")
    add_packing(p)
    p.add_argument("--score-files", nargs="*", default=[])
    p.add_argument("--show", type=int, default=25)
    args = parser.parse_args()
    {"candidates": candidates, "score": score, "coverage": coverage, "sweep": sweep, "reader": reader,
     "no-answer": no_answer, "silence": silence}[args.command](args)


if __name__ == "__main__":
    main()
