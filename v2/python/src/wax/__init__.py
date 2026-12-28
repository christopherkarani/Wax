"""Memory for AI agents, on your own computer.

    from wax import Wax

    with Wax("memory.wax") as wax:
        wax.remember("The rent is due on the first.")
        print(wax.recall("when do I have to pay for the flat?").hits[0].text)
"""

from ._store import Wax
from ._types import (
    Answer,
    Brief,
    Device,
    Forgotten,
    Hit,
    Imported,
    Match,
    Memory,
    Moved,
    NewMemory,
    Rule,
    Saved,
    Sharing,
    Source,
    Space,
    Stats,
    Synced,
    Took,
    WaxError,
    Who,
)

__all__ = [
    "Answer",
    "Brief",
    "Device",
    "Forgotten",
    "Hit",
    "Imported",
    "Match",
    "Memory",
    "Moved",
    "NewMemory",
    "Rule",
    "Saved",
    "Sharing",
    "Source",
    "Space",
    "Stats",
    "Synced",
    "Took",
    "Wax",
    "WaxError",
    "Who",
]
