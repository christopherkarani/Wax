"""Writes the licenses of everything that becomes part of Wax, for those who get it without its source.

    python3 release/licenses.py <target> <file>

It fails if anything is under a license that asks for more than to be named.
"""

import html
import json
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
FREE = {
    "0BSD", "Apache-2.0", "BSD-2-Clause", "BSD-3-Clause", "BSL-1.0", "CC0-1.0", "CDLA-Permissive-2.0", "ISC", "MIT",
    "Unicode-3.0", "Unlicense", "Zlib",
}  # fmt: skip

MIT = """Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of
the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE."""

MODEL = (
    "e5-small-v2, the text model, https://huggingface.co/intfloat/e5-small-v2 (MIT)",
    "Copyright (c) Microsoft Corporation",
)
MUSL = (
    "musl, the C library, also as a part of wasi-libc, https://musl.libc.org (MIT)",
    "Copyright © 2005-2020 Rich Felker, et al.",
)
SQLITE = "SQLite, https://sqlite.org (public domain)"
LINE = f"\n\n{'=' * 100}\n\n"


def programs(target):
    """What is made for these computers."""
    if "android" in target:
        return {"wax-jni"}
    if "wasm" in target:
        return {"wax-web"}
    return {"wax-ffi"} if "ios" in target else {"wax-cli", "wax-ffi", "wax-server"}


def free(license):
    """Whether one can choose a license that only asks to be named."""
    words = re.findall(r"[()]|[^\s()/]+|/", re.sub(r"\s+WITH\s+\S+", "", license))
    python = {"AND": "and", "OR": "or", "/": "or", "(": "(", ")": ")"}
    return eval(" ".join(python.get(w) or str(w in FREE) for w in words), {})


def crates(target):
    """What the programs are made from, without what only builds or tests them."""
    args = ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target]
    all = json.loads(subprocess.run(args, cwd=HERE, check=True, stdout=subprocess.PIPE).stdout)
    needs = {
        n["id"]: [d["pkg"] for d in n["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
        for n in all["resolve"]["nodes"]
    }
    todo, seen = [p["id"] for p in all["packages"] if p["name"] in programs(target)], set()
    while todo:
        if (id := todo.pop()) not in seen:
            seen.add(id)
            todo += needs[id]
    return [p for p in all["packages"] if p["id"] in seen and p["source"]]


def texts(license, files):
    """What to pass on of these license files, by name. Where one may choose, MIT, which also names who wrote it."""
    if " OR " in license or "/" in license:
        mit = any(re.search("MIT", name, re.I) for name in files)
        files = {
            n: t for n, t in files.items() if not (mit and re.search("APACHE|UNLICENSE|BOOST|BSL|ZLIB|LGPL", n, re.I))
        }
    return [text.strip() for _, text in sorted(files.items())]


def of_crate(crate):
    """Every license file of a crate, also those of what it has taken from others."""
    folder = Path(crate["manifest_path"]).parent
    named = re.compile(r"(UN)?LICEN[CS]E|COPYING|NOTICE|COPYRIGHT", re.I)
    files = [f for f in folder.rglob("*") if named.match(f.name) and f.suffix not in {".rs", ".py"} and f.is_file()]
    return {f.relative_to(folder).as_posix(): f.read_text("utf-8", "replace") for f in files}


def of_rust():
    """What the standard library of Rust is made from, as Rust says itself: about all of it, and for each crate in it."""
    root = subprocess.run(
        ["rustc", "--print", "sysroot"], cwd=HERE, check=True, stdout=subprocess.PIPE, encoding="utf-8"
    ).stdout.strip()
    said = Path(root, "share/doc/rust/COPYRIGHT-library.html").read_text("utf-8")
    plain = lambda part: html.unescape(re.sub(r"<[^>]+>", "", part)).strip()  # noqa: E731
    own, *others = said.split("<h3>")
    crates = []
    for other in others:
        files = re.findall(r"<summary>(.*?)</summary>\s*<pre>(.*?)</pre>", other, re.S)
        license = re.search(r"License:</b>(.*?)</p>", other)[1]
        crates.append(
            (plain(other.split("</h3>")[0]).lstrip("📦 "), plain(license), {plain(n): plain(t) for n, t in files})
        )
    if len(crates) < 50:
        raise SystemExit("Rust writes down its licenses in another way than before.")
    # Without the table of contents, and without the heading of the list.
    own = (
        own[own.index("<h1>") : own.index("<h2>Table")]
        + own[own.index('<h2 id="short') : own.index('<h2 id="out-of-tree')]
    )
    return re.sub(r"\s*\n\s*\n\s*", "\n\n", plain(own)), crates


def main(target, file):
    by_text, bare = {}, []

    def add(name, license, files):
        if not license or not free(license):
            raise SystemExit(f"{name} is under {license or 'no license that it names'}.")
        name = f"{name} ({license})"
        for text in texts(license, files):
            names = by_text.setdefault(" ".join(text.split()), (text, []))[1]
            if name not in names:
                names.append(name)
        if not files:
            if not re.search(r"Apache-2\.0( OR|$)", license):
                raise SystemExit(f"{name} comes without its license.")
            bare.append(name)

    for crate in sorted(crates(target), key=lambda c: (c["name"], c["version"])):
        url = crate["repository"] or f"https://crates.io/crates/{crate['name']}"
        add(f"{crate['name']} {crate['version']}, {url}", crate["license"], of_crate(crate))
    rust, inside = of_rust()
    for name, license, files in inside:
        # These are only there on kinds of computers that Wax is not made for.
        if not name.startswith(("fortanix-sgx-abi", "vex-sdk")):
            add(f"{name}, in the standard library of Rust", license, files)
    for name, copyright in [MODEL, *([MUSL] if "musl" in target or "wasm" in target else [])]:
        by_text[name] = (f"{copyright}\n\n{MIT}", [name])
    out = [
        "Wax is under the Apache License 2.0, which is in the file LICENSE. It contains what follows, each part of it under\nits own license.",
        SQLITE,
        *("\n".join(names) + f"\n\n{text}" for text, names in by_text.values()),
    ]
    if bare:
        out.append(
            "\n".join(bare)
            + "\n\nThese come without the text of the Apache License 2.0, which is the one in the file LICENSE."
        )
    Path(file).write_text(LINE.join([*out, rust]) + "\n", "utf-8", newline="\n")


if __name__ == "__main__":
    main(*sys.argv[1:])
