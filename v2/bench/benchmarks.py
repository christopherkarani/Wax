"""LoCoMo, LongMemEval and BEAM: what was said in them, the questions about it, how an answer is asked
for, and how it is judged. The prompts are those of each benchmark, word for word, so that the numbers
can be compared with others."""

import ast
import json
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone


@dataclass
class Question:
    id: str
    # Each conversation has a space of its own, and a question is only about one.
    space: str
    text: str
    kind: str
    # The keys of the messages that the answer is in. Not known for all.
    evidence: list
    # What the judge needs.
    gold: dict = field(default_factory=dict)
    # When it is asked, in milliseconds since 1970, if that is known.
    now: int | None = None


@dataclass
class Prompt:
    id: str
    text: str
    system: str = "You are a helpful assistant."


def the_day_after(memories):
    """When questions are asked that do not say when: the day after the last of what was said."""
    return max(m["at"] for m in memories) + 86_400_000


def milliseconds(time):
    return int(time.replace(tzinfo=timezone.utc).timestamp() * 1000)


class LoCoMo:
    """Ten long conversations between two people. Asked and judged as in the evaluation of Mem0
    (github.com/mem0ai/mem0, evaluation/, commit aae5989e), which leaves out the questions that have
    no answer."""

    name = "locomo"
    file = "locomo10.json"
    url = "https://raw.githubusercontent.com/snap-research/locomo/main/data/locomo10.json"
    KINDS = {1: "several places", 2: "time", 3: "open", 4: "one place"}

    READER_SYSTEM = (
        "You are a helpful assistant that can answer questions based on the provided context."
        "If the question involves timing, use the conversation date for reference."
        "Provide the shortest possible answer."
        "Use words directly from the conversation when possible."
        "Avoid using subjects in your answer."
    )
    READER = "\n# Question: \n{question}\n\n# Context: \n{context}\n\n# Short answer:\n"
    JUDGE = """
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
Gold answer: {gold}
Generated answer: {answer}

First, provide a short (one sentence) explanation of your reasoning, then finish with CORRECT or WRONG.
Do NOT include both CORRECT and WRONG in your response, or it will break the evaluation script.

Just return the label CORRECT or WRONG in a json format with the key as "label".
"""

    def __init__(self, folder):
        self.talks = json.loads((folder / self.file).read_text())

    def questions(self):
        for c, talk in enumerate(self.talks):
            memories = list(self.memories(f"conv{c}"))
            known, now = {m["key"] for m in memories}, the_day_after(memories)
            for i, q in enumerate(talk["qa"]):
                if q["category"] == 5:
                    continue
                turns = re.findall(r"D\d+:\d+", " ".join(q["evidence"]))
                evidence = [k for k in (f"conv{c}|{t}" for t in turns) if k in known]
                gold = {"answer": str(q["answer"])}
                yield Question(
                    f"conv{c}_q{i}", f"conv{c}", q["question"], self.KINDS[q["category"]], evidence, gold, now
                )

    def memories(self, space):
        talk = self.talks[int(space.removeprefix("conv"))]["conversation"]
        for name in sorted((k for k in talk if re.fullmatch(r"session_\d+", k)), key=lambda k: int(k[8:])):
            begun = milliseconds(datetime.strptime(talk[f"{name}_date_time"], "%I:%M %p on %d %B, %Y"))
            for i, turn in enumerate(talk[name]):
                yield {
                    "text": f"{turn['speaker']}: {turn['text']}",
                    "who": "user",
                    "space": space,
                    "thread": turn["dia_id"].split(":")[0],
                    "at": begun + i * 60_000,
                    "key": f"{space}|{turn['dia_id']}",
                }

    def ask(self, q, brief):
        return Prompt(q.id, self.READER.format(question=q.text, context=brief), self.READER_SYSTEM)

    def judge(self, q, answer):
        yield Prompt("", self.JUDGE.format(question=q.text, gold=q.gold["answer"], answer=answer))

    def score(self, q, answer, said):
        label = re.search(r'"label"\s*:\s*"(CORRECT|WRONG)"', said[""])
        return float(label[1] == "CORRECT" if label else "CORRECT" in said[""] and "WRONG" not in said[""])

    def total(self, scores):
        return mean([s for all in scores.values() for s in all])


class LongMemEval:
    """500 questions, each about some fifty conversations of its own with an assistant. Asked and judged
    as in github.com/xiaowu0162/LongMemEval."""

    name = "longmemeval"
    file = "longmemeval_s_cleaned.json"
    url = "https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/longmemeval_s_cleaned.json"

    READER = (
        "I will give you several history chats between you and a user. Please answer the question based on the "
        "relevant chat history. Answer the question step by step: first extract all the relevant information, and "
        "then reason over the information to get the answer.\n\n\nHistory Chats:\n\n{}\n\nCurrent Date: {}\n"
        "Question: {}\nAnswer (step by step):"
    )
    # Every judge gets the beginning, something for the kind of question, and the end.
    CORRECT = (
        "I will give you a question, a correct answer, and a response from a model. Please answer yes if the "
        "response contains the correct answer. Otherwise, answer no. "
    )
    STEPS = (
        "If the response is equivalent to the correct answer or contains all the intermediate steps to get the "
        "correct answer, you should also answer yes. If the response only contains a subset of the information "
        "required by the answer, answer no. "
    )
    DAYS = (
        "In addition, do not penalize off-by-one errors for the number of days. If the question asks for the number "
        "of days/weeks/months, etc., and the model makes off-by-one errors (e.g., predicting 19 days when the answer "
        "is 18), the model's response is still correct. "
    )
    UPDATE = (
        "If the response contains some previous information along with an updated answer, the response should be "
        "considered as correct as long as the updated answer is the required answer."
    )
    END = (
        "\n\nQuestion: {}\n\nCorrect Answer: {}\n\nModel Response: {}\n\nIs the model response correct? "
        "Answer yes or no only."
    )
    PREFERENCE = (
        "I will give you a question, a rubric for desired personalized response, and a response from a model. Please "
        "answer yes if the response satisfies the desired response. Otherwise, answer no. The model does not need to "
        "reflect all the points in the rubric. The response is correct as long as it recalls and utilizes the user's "
        "personal information correctly.\n\nQuestion: {}\n\nRubric: {}\n\nModel Response: {}\n\nIs the model response "
        "correct? Answer yes or no only."
    )
    NO_ANSWER = (
        "I will give you an unanswerable question, an explanation, and a response from a model. Please answer yes if "
        "the model correctly identifies the question as unanswerable. The model could say that the information is "
        "incomplete, or some other information is given but the asked information is not.\n\nQuestion: {}\n\n"
        "Explanation: {}\n\nModel Response: {}\n\nDoes the model correctly identify the question as unanswerable? "
        "Answer yes or no only."
    )
    JUDGES = {
        "temporal-reasoning": CORRECT + STEPS + DAYS + END,
        "knowledge-update": CORRECT + UPDATE + END,
        "single-session-preference": PREFERENCE,
        "no answer": NO_ANSWER,
    }

    def __init__(self, folder):
        self.all = {q["question_id"]: q for q in json.loads((folder / self.file).read_text())}

    @staticmethod
    def time(text):
        # Such as 2023/05/30 (Tue) 23:40.
        return milliseconds(datetime.strptime(re.sub(r" \(\w+\)", "", text), "%Y/%m/%d %H:%M"))

    def questions(self):
        for id, q in self.all.items():
            evidence = [
                f"{id}|{s}|{i}"
                for s, turns in zip(q["haystack_session_ids"], q["haystack_sessions"])
                for i, turn in enumerate(turns)
                if turn.get("has_answer") and turn["content"].strip()
            ]
            kind = "no answer" if "_abs" in id else q["question_type"]
            gold = {"answer": q["answer"], "today": q["question_date"]}
            yield Question(id, id, q["question"], kind, evidence, gold, self.time(q["question_date"]))

    def memories(self, space):
        q = self.all[space]
        for s, date, turns in zip(q["haystack_session_ids"], q["haystack_dates"], q["haystack_sessions"]):
            begun = self.time(date)
            for i, turn in enumerate(turns):
                if turn["content"].strip():
                    yield {
                        "text": turn["content"],
                        "who": "user" if turn["role"] == "user" else "agent",
                        "space": space,
                        "thread": s,
                        "at": begun + i * 1000,
                        "key": f"{space}|{s}|{i}",
                    }

    def ask(self, q, brief):
        return Prompt(q.id, self.READER.format(brief, q.gold["today"], q.text))

    def judge(self, q, answer):
        judge = self.JUDGES.get(q.kind, self.CORRECT + self.STEPS + self.END)
        yield Prompt("", judge.format(q.text, q.gold["answer"], answer))

    def score(self, q, answer, said):
        return float(is_yes(said[""]))

    def total(self, scores):
        return mean([s for all in scores.values() for s in all])


class Beam:
    """Twenty conversations of about 100,000 tokens with an assistant. Asked and judged as in
    github.com/mohammadtavakoli78/BEAM, commit b2da22ea, whose prompts are read from there."""

    name = "beam"
    file = "BEAM"
    url = "https://github.com/mohammadtavakoli78/BEAM"

    SAME_SYSTEM = """
            You are a binary classifier.
            If the TWO snippets describe the SAME event/fact, reply **YES**
            Otherwise reply **NO**. No extra words.
            DO NOT provide any exaplanation.
        """
    SAME = """First snippet: {first} \n
                       Second snippet: {second}
                    """

    def __init__(self, folder):
        self.folder = folder / self.file
        talks = self.folder / "chats/100K"
        self.talks = {t.name: t for t in sorted(talks.iterdir(), key=lambda t: t.name) if t.name.isdigit()}

    def messages(self, space):
        """The messages of a conversation in order. The questions name them by their number."""
        for b, batch in enumerate(json.loads((self.talks[space] / "chat.json").read_text())):
            yield from ((b, m) for turn in batch["turns"] for m in turn)

    def questions(self):
        for space, folder in sorted(self.talks.items(), key=lambda t: int(t[0])):
            memories = list(self.memories(space))
            known, now = {m["key"] for m in memories}, the_day_after(memories)
            all = json.loads((folder / "probing_questions/probing_questions.json").read_text())
            for kind, some in all.items():
                for i, q in enumerate(some):
                    evidence = [f"{space}|{n}" for n in sorted(set(numbers(q.get("source_chat_ids"))))]
                    # Where one is not there, the numbers are of another version of the conversation.
                    evidence = evidence if set(evidence) <= known else []
                    gold = {"rubric": q["rubric"]}
                    yield Question(f"100K-{space}-{kind}-{i}", space, q["question"], kind, evidence, gold, now)

    def memories(self, space):
        # Only the day of the first message of each part is known. A minute for each keeps the others in order.
        begun = milliseconds(datetime(2024, 1, 1))
        for n, (batch, m) in enumerate(self.messages(space)):
            if day := m.get("time_anchor"):
                begun = milliseconds(datetime.strptime(day, "%B-%d-%Y")) - n * 60_000
            if m["content"].strip():
                yield {
                    "text": m["content"],
                    "who": "user" if m["role"].lower() == "user" else "agent",
                    "space": space,
                    "thread": f"100K-{space}-b{batch}",
                    "at": begun + n * 60_000,
                    "key": f"{space}|{n}",
                }

    def prompt(self, name):
        for node in ast.parse((self.folder / "src/prompts.py").read_text()).body:
            if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", None) == name:
                return ast.literal_eval(node.value)
        raise SystemExit(f"there is no {name} in {self.folder}/src/prompts.py")

    def ask(self, q, brief):
        prompt = self.prompt("answer_generation_for_rag")
        return Prompt(q.id, prompt.replace("<context>", brief).replace("<question>", q.text))

    def judge(self, q, answer):
        rubric = q.gold["rubric"]
        if q.kind != "event_ordering":
            prompt = self.prompt("unified_llm_judge_base_prompt")
            for i, item in enumerate(rubric):
                yield Prompt(str(i), prompt.replace("<rubric_item>", item).replace("<llm_response>", answer))
            return
        for l, line in enumerate(answer.split("\n")):
            for i, item in enumerate(rubric):
                yield Prompt(f"{l}|{i}", self.SAME.format(first=item, second=line), self.SAME_SYSTEM)

    def score(self, q, answer, said):
        rubric = q.gold["rubric"]
        if q.kind != "event_ordering":
            return mean([points(said[str(i)]) for i in range(len(rubric))])
        # Each line stands for the first event that it is about and that no other line stands for.
        found = []
        for l, line in enumerate(answer.split("\n")):
            same = (i for i, item in enumerate(rubric) if item not in found and is_yes(said[f"{l}|{i}"]))
            i = next(same, None)
            found.append(line if i is None else rubric[i])
        all = list(dict.fromkeys(rubric + found))
        places = [{item: n for n, item in enumerate(some)} for some in (rubric, found)]
        tau = kendall(*([p.get(item, len(all)) for item in all] for p in places))
        return (tau + 1) / 2 if tau is not None else 0.0

    def total(self, scores):
        return mean([mean(all) for all in scores.values()])


ALL = {b.name: b for b in (LoCoMo, LongMemEval, Beam)}


def mean(all):
    return sum(all) / len(all) if all else 0.0


def numbers(value):
    """All numbers in lists in lists."""
    if isinstance(value, dict):
        value = list(value.values())
    if isinstance(value, list):
        return [n for v in value for n in numbers(v)]
    return [int(value)] if isinstance(value, int) or isinstance(value, str) and value.isdigit() else []


def is_yes(said):
    """Whether a judge says yes. Most only say that or no. Of what others say, their verdict counts."""
    said = said.lower().replace("_", " ").replace("yes or no", "")
    verdict = re.findall(r"\b(?:answer|label|judge?ment|verdict|conclusion)\b\W*(?:is\b)?\W*(yes|no)\b", said)
    begins = re.match(r"\W*(yes|no)\b(?! doubt)", said)
    # Such as "It does not contain it. No."
    ends = re.search(r"\b(yes|no)\W*$", said)
    found = verdict[-1] if verdict else begins[1] if begins else ends[1] if ends else None
    if found is None:
        print(f"  taken for a no, because it says neither: {said.strip()[-200:]}", file=sys.stderr)
    return found == "yes"


def points(said):
    """What the judge of BEAM gives: 0, 0.5 or 1."""
    found = re.search(r'"score"\s*:\s*\[?\s*"?([01](?:\.\d+)?)', said)
    if not found:
        raise ValueError(f"the judge gave no score: {said[:200]!r}")
    return float(found[1])


def kendall(a, b):
    """Kendall's tau-b, or None if one of the two is all the same."""
    more = less = only_a = only_b = 0
    for i in range(len(a)):
        for j in range(i):
            x, y = a[i] - a[j], b[i] - b[j]
            if x and y:
                more, less = more + (x * y > 0), less + (x * y < 0)
            else:
                only_a, only_b = only_a + bool(x), only_b + bool(y)
    all = (more + less + only_a) * (more + less + only_b)
    return (more - less) / all**0.5 if all else None
