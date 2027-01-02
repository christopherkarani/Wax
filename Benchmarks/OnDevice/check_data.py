#!/usr/bin/env python3
"""Checks the questions against the chats, without any model."""
import re
import benchdata as b

messages = {m.id: m for m in b.persona()}
everything = {m.id: m for m in b.persona()}
bad = 0
for m in everything.values():
    if (m.who == "user" or m.id.startswith("adv")) and m.evidence and m.evidence not in m.text:
        print("evidence", m.id); bad += 1
qs = b.questions()
for q in qs:
    for g in q.gold:
        if g not in everything:
            print(q.id, "no message", g); bad += 1
    if q.kind in ("infer", "when", "unknown"):
        continue
    text = b.normal(" ".join(" ".join(m.text for m in everything.values() if m.chat == everything[g].chat) for g in q.gold if g in everything))
    for group in q.accept:
        if not any(re.search(p, text) for p in group):
            print(q.id, q.text, group)
print(len(messages), "messages,", len(qs), "questions,", bad, "errors")
