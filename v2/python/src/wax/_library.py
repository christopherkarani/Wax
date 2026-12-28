"""The C library that does all the work."""

import ctypes
import json
import os
import sys
from functools import cache
from pathlib import Path
from typing import Any

from ._types import WaxError

NAME = {"win32": "wax_ffi.dll", "darwin": "libwax_ffi.dylib"}.get(sys.platform, "libwax_ffi.so")


@cache
def library() -> ctypes.CDLL:
    here = Path(__file__).resolve().parent
    # In the wheel it is next to this file. In the repository it is where cargo puts it.
    places = [here / NAME, *(p / "target" / "release" / NAME for p in here.parents[2:3])]
    if own := os.environ.get("WAX_LIBRARY"):
        places = [Path(own)]
    path = next((p for p in places if p.exists()), None)
    if path is None:
        raise ImportError(f"{NAME} is missing. This package may not be for this kind of computer.")
    lib = ctypes.CDLL(str(path))
    # Not as c_char_p, because then nobody could give the reply back.
    lib.wax_open.restype = lib.wax_call.restype = ctypes.c_void_p
    lib.wax_open.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_void_p)]
    lib.wax_call.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
    lib.wax_close.argtypes = lib.wax_free.argtypes = [ctypes.c_void_p]
    lib.wax_close.restype = lib.wax_free.restype = None
    lib.wax_version.restype = ctypes.c_char_p
    lib.wax_version.argtypes = []
    return lib


def result(reply: int) -> dict[str, Any]:
    """What a reply says, which is given back here."""
    try:
        said: dict[str, dict[str, Any]] = json.loads(ctypes.string_at(reply))
    finally:
        library().wax_free(reply)
    if (error := said.get("error")) is not None:
        raise WaxError(error["kind"], error["message"])
    return said["ok"]
