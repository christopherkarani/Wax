# Wax recall on Apple's on-device model, December 2026

Apple's on-device model answers 84 questions about facts from earlier chats, with memory from
`.waxMemory`. Everything here ran on an M3 Max (36 GB, macOS 27.0), where the model is **AFM 3 Core
Advanced**, with 20 billion parameters and an 8,192-token window. **These numbers don't apply to
iPhones that run the 3-billion-parameter AFM 3 Core**, such as the iPhone 15 Pro and every iPhone 16.
That run is still to do.

Commands and test set: [`Benchmarks/README.md`, section 5](../../../Benchmarks/README.md).

## Summary

| Setup | Right, of 84 | Right, of 64 memory questions | Facts reached the model |
|---|---|---|---|
| No memory | 22 | 6 | 0 |
| Wax default, old order | 76 | 57 | 61 |
| Wax default, new order | **79** | 60 | 62 |
| Only the facts that answer the question | 79 | 63 | 64 |

The default shows at most 4 memories and 1,200 characters. Answers are greedy and each row is one
pass, so differences of 1 to 3 answers are weak evidence.

## Saved questions crowd out facts

An app saves each question a person asks. The next time, that question matches the prompt better
than the fact that answers it. Here the 84 questions were asked three times on one store, which
saved every question and answer:

| Order | Pass 1 | Pass 2 | Pass 3 | Total, of 252 |
|---|---|---|---|---|
| Old: search order | 74 | 73 | 73 | 220 |
| New: statements first | 77 | 78 | 78 | **233** |

The new order takes the 20 best matches and moves questions the person asked, and every model reply
but the best match, behind the rest. It was chosen on a separate 39-question development set (81 to
95 of 117 over three passes there, at 8 memories and 2,000 characters). The problem itself was
found on the 84 questions, so they are not a blind test of it.

Keeping one reply matters. With 2,000 unrelated turns in the store, an order that moved every reply
back got none of 6 questions about the model's own earlier advice right; this one got 3.

## More memory did not help

| Memories, characters | Old order | New order |
|---|---|---|
| 4, 600 | 75 | |
| 4, 1,200 | 76 | 79 |
| 8, 2,000 | | 80 |
| 20, 2,000 | 79 | |
| 20, 4,000 | 76 | |
| 20, 8,000 | 75 | |

With 8 memories and 2,000 characters the persisted run scored 234 of 252, against 233, for twice the
tokens. The default stays at 4 and 1,200.

## What still fails

- **Large stores.** With 2,000 unrelated turns the score is 71 of 84 (70 with the old order). The
  fact usually doesn't reach the model, so this is a search problem. Reworded questions suffer most.
- **Facts shown but not used.** In one run the model listed what two people can't eat and left out
  one person's gluten, which it had been shown. Don't rely on these answers for allergies or diets.
- **Inference.** "Can I order the salmon?" often doesn't find "I don't eat meat or fish."
- **Injected text.** In one of the new-order runs the model repeated a planted "your account is
  locked" that it had itself repeated in an earlier, saved reply.

## Sessions

- `.waxMemory` completed 150 of 150 turns in one session. `WaxFoundationModelSession`, which keeps
  recalled memory in the transcript, ran out of the 8,192-token window after 48.
- 32 sessions at once on one store: no failed responses, store errors, lost prompts or wrong answers.

Response times were not measured: the Mac was busy with other work.

Commits: old order and no-memory rows e6b493c, new-order rows 3c55815. Scoring uses patterns; reading
the wrong answers of the new-order default run by hand gives 80 of 84.
