# Wax for Python (in development)

Memory for AI agents, on your own computer. Save what was said, and find it again by what it means.
Nothing leaves the computer, and there is no server to run.

```python
from wax import Wax

with Wax("memory.wax") as wax:
    wax.remember("The rent is due on the first.")

    answer = wax.recall("when do I have to pay for the flat?")
    print(answer.hits[0].text)
```

To give a language model what it needs to answer a question, ask for a brief of so many tokens:

```python
brief = wax.brief("when do I have to pay for the flat?", tokens=2000)
prompt = f"Notes:\n\n{brief.text}\nQuestion: when do I have to pay for the flat?"
```

A brief begins with what the user asked for from now on, such as "always answer in French". Then comes
what fits the question, with who said it and when. Each part has a number, such as `[m3]`, and
`brief.sources` tells which memory that is.

Tell Wax who said something, and where it belongs, and it finds more:

```python
from wax import NewMemory

wax.remember_all([
    NewMemory(text="Which paint did we choose?", space="boat", thread="monday"),
    NewMemory(text="The dark blue one.", who="agent", space="boat", thread="monday"),
])
```

`forget` erases a text for good, from the index too. `correct` replaces it and keeps the history.

Threads can share one `Wax`, and several programs can have the same store open. In `asyncio`, use
`await asyncio.to_thread(wax.recall, "...")`.

The package also has the `wax` command, which gives the same memory to Claude Code, Codex and other
agents. The model that reads the texts is English.

## Work on it

```sh
cargo build --release                         # in v2, makes the library
PYTHONPATH=src python3 -m unittest discover -s tests
pip wheel --no-deps -w dist .                 # for computers like this one
```
