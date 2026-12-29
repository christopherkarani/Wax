"""Installs what release/build.py made in new, empty folders, and tries it, without the Internet.

python3 release/try.py <folder> [programs] [python] [node]
"""

import contextlib
import hashlib
import http.server
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import zipfile
from pathlib import Path

WINDOWS = sys.platform == "win32"
SYSTEM = {"win32": "windows", "darwin": "macos"}.get(sys.platform, "linux")
CPU = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64", "amd64": "x64"}[platform.machine().lower()]
TEXT, QUESTION = "The rent is due on the first.", "when do I have to pay for the flat?"
IN_PYTHON = f"""
from wax import Wax
with Wax("python.wax") as wax:
    wax.remember({TEXT!r})
    print(wax.recall({QUESTION!r}).hits[0].text)
import wax, pathlib
print(next(f for f in pathlib.Path(wax.__file__).parent.iterdir() if "wax_ffi" in f.name))
"""
IN_NODE = f"""
import {{ Wax }} from "waxmcp";
const wax = await Wax.open("node.wax");
await wax.remember({TEXT!r});
console.log((await wax.recall({QUESTION!r})).hits[0].text);
await wax.close();
"""


def run(*args, cwd, asks="", **more):
    # Nothing of this computer's own settings, so that it is as for anybody else. An agent may not do all that is tried here.
    own = re.compile("PYTHON|PIP_|npm_|WAX_|CLAUDE|CODEX|LD_|DYLD_|.*_PROXY$", re.I)
    env = {k: v for k, v in os.environ.items() if not own.match(k)}
    args = [shutil.which(str(args[0])), *map(str, args[1:])]
    done = subprocess.run(args, cwd=cwd, env=env | more, input=asks, stdout=subprocess.PIPE, encoding="utf-8")
    if done.returncode:
        raise SystemExit(f"{args} failed: {done.stdout}")
    return done.stdout


def the_command(wax, folder, version):
    store = folder / "command.wax"
    assert run(wax, "--version", cwd=folder).split() == ["wax", version], wax
    run(wax, "--store", store, "remember", TEXT, cwd=folder)
    assert TEXT in run(wax, "--store", store, "recall", QUESTION, cwd=folder), wax


def the_only(folder, pattern):
    files = list(folder.glob(pattern))
    assert len(files) == 1, f"{pattern}: {files}"
    return files[0]


def has_licenses(texts):
    """What is in the files of a package, by their names without folders."""
    assert "Apache License" in texts["LICENSE"]
    for part in ("e5-small-v2", "SQLite", "hashbrown", "Unicode"):
        assert part in texts["LICENSE-THIRD-PARTY.txt"], part


def needs_nothing(program):
    """Whether every computer has what it needs, which this one with all its tools does not show."""
    content = program.read_bytes()
    if WINDOWS:
        assert b"vcruntime" not in content.lower(), program
    if SYSTEM == "linux":
        assert b"/ld-linux" not in content and b"/ld-musl" not in content, program


def programs(packages, folder):
    one_kind(packages, folder, CPU)
    if SYSTEM == "macos" and CPU == "arm64":
        # These also run what is for Intel, once that is installed.
        if subprocess.run(["arch", "-x86_64", "/usr/bin/true"], stderr=subprocess.DEVNULL).returncode:
            print("programs: this Mac cannot try those for Intel")
        else:
            one_kind(packages, folder / "intel", "x64")


def one_kind(packages, folder, cpu):
    folder.mkdir(exist_ok=True)
    file = the_only(packages, f"wax-*-{SYSTEM}-{cpu}.*")
    with zipfile.ZipFile(file) if WINDOWS else tarfile.open(file) as packed:
        packed.extractall(folder, **{} if WINDOWS else {"filter": "data"})
    inside = folder / re.sub(r"\.zip$|\.tar\.gz$", "", file.name)
    has_licenses({f.name: f.read_text("utf-8") for f in inside.glob("LICENSE*")})
    wax, server = (inside / (name + (".exe" if WINDOWS else "")) for name in ("wax", "wax-server"))
    needs_nothing(wax)
    needs_nothing(server)
    the_command(wax, folder, inside.name.removeprefix("wax-").removesuffix(f"-{SYSTEM}-{cpu}"))
    two_devices(wax, server, folder)


def two_devices(wax, server, folder):
    """One saves something, and the other finds it, through a server."""
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    settings = {"WAX_SERVER_LISTEN": f"127.0.0.1:{port}", "WAX_SERVER_DATABASE": str(folder / "server.db")}
    serving = subprocess.Popen([server], cwd=folder, env=os.environ | settings)
    try:
        for _ in range(100):
            with contextlib.suppress(OSError):
                socket.create_connection(("127.0.0.1", port), 1).close()
                break
            time.sleep(0.1)
        name, path = "localhost", os.environ["PATH"]
        if SYSTEM == "linux":
            # A stand-in for a computer nearby, which only the system knows by its name.
            name = "try.local"
            (folder / "bin").mkdir()
            (folder / "bin/getent").write_text(
                '#!/bin/sh\n[ "$*" = "ahosts -- try.local" ] && echo "127.0.0.1 STREAM try.local"\n'
            )
            (folder / "bin/getent").chmod(0o755)
            path = f"{folder / 'bin'}:{path}"
        first, second = ((wax, "--store", folder / f"{which}.wax") for which in ("first", "second"))
        run(*first, "remember", TEXT, cwd=folder)
        run(*first, "sync", "start", f"http://{name}:{port}", "--name", "First", cwd=folder, PATH=path)
        code = run(*first, "sync", "code", cwd=folder)
        run(*second, "sync", "join", f"http://{name}:{port}", "--name", "Second", cwd=folder, asks=code, PATH=path)
        assert TEXT in run(*second, "recall", QUESTION, cwd=folder)
    finally:
        serving.kill()
        serving.wait()


def python(packages, folder):
    for file in packages.glob("wax_memory-*.whl"):
        with zipfile.ZipFile(file) as wheel:
            has_licenses({n.split("/")[-1]: wheel.read(n).decode() for n in wheel.namelist() if "/licenses/" in n})
        assert SYSTEM != "macos" or "-macosx_14_0_" in file.name, file
    run(sys.executable, "-m", "venv", "own", cwd=folder)
    own = folder / "own" / ("Scripts" if WINDOWS else "bin")
    # pip takes the one that is for this computer.
    run(
        own / "python",
        "-m",
        "pip",
        "install",
        "--quiet",
        "--no-index",
        "--pre",
        "--find-links",
        packages,
        "wax-memory",
        cwd=folder,
    )
    said = run(own / "python", "-X", "utf8", "-c", IN_PYTHON, cwd=folder).split("\n")
    assert said[0] == TEXT, said
    needs_nothing(folder / said[1]) if WINDOWS else None
    the_command(
        own / "wax",
        folder,
        the_only(packages, f"wax-*-{SYSTEM}-{CPU}.*").name.split(f"-{SYSTEM}")[0].removeprefix("wax-"),
    )


def in_npm(file):
    with tarfile.open(file) as packed:
        return {
            m.name.removeprefix("package/"): packed.extractfile(m).read()
            for m in packed
            if not m.name.endswith((".exe", "bin/wax"))
        }


class Registry(http.server.BaseHTTPRequestHandler):
    """What npm asks for packages, with those in `files`. It knows of those for other computers, but does not have them."""

    files = {}

    def do_GET(self):
        path = self.path.strip("/")
        if file := next((f for f in self.files.values() if f.name == path), None):
            return self.reply(file.read_bytes())
        about = json.loads(in_npm(self.files["waxmcp"])["package.json"])
        version, dist = about["version"], {}
        if path in self.files:
            about = json.loads(in_npm(self.files[path])["package.json"])
            dist = {"shasum": hashlib.sha1(self.files[path].read_bytes()).hexdigest()}
        elif about["optionalDependencies"].get(path) == version:
            system, cpu = path.split("-")[1:]
            about = {"name": path, "version": version, "os": [system], "cpu": [cpu]}
        else:
            return self.send_error(404)
        to = self.files[path].name if path in self.files else f"{path}-is-for-others.tgz"
        about["dist"] = dist | {"tarball": f"http://127.0.0.1:{self.server.server_port}/{to}"}
        self.reply(json.dumps({"name": path, "dist-tags": {"latest": version}, "versions": {version: about}}).encode())

    def reply(self, content):
        self.send_response(200)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def log_message(self, *_):
        pass


def node(packages, folder):
    for file in packages.glob("waxmcp-*.tgz"):
        name = re.match(r"(.+?)-\d", file.name)[1]
        Registry.files[name] = file
        inside = in_npm(file)
        if name != "waxmcp":
            has_licenses({n: t.decode() for n, t in inside.items()})
            continue
        assert {
            "LICENSE",
            "README.md",
            "index.js",
            "index.d.ts",
            "calls.js",
            "calls.d.ts",
            "command.js",
            "bin/wax.js",
        } < set(inside)
        # A shell takes a line end of Windows for part of the last word.
        ends = [name for name, text in inside.items() if b"\r" in text]
        assert not ends, ends
    registry = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Registry)
    threading.Thread(target=registry.serve_forever, daemon=True).start()
    (folder / "package.json").write_text('{"type": "module"}')
    # npm takes the one that is for this computer.
    own = "--registry", f"http://127.0.0.1:{registry.server_port}", "--cache", folder / "cache"
    run("npm", "install", "--silent", "--no-audit", "--no-fund", *own, "waxmcp", cwd=folder)
    (folder / "try.js").write_text(IN_NODE, "utf-8")
    assert run("node", "try.js", cwd=folder).strip() == TEXT
    version = json.loads(in_npm(Registry.files["waxmcp"])["package.json"])["version"]
    the_command(folder / "node_modules/.bin/wax", folder, version)
    registry.shutdown()


if __name__ == "__main__":
    packages, *only = sys.argv[1:]
    for what in (programs, python, node):
        if not only or what.__name__ in only:
            # A name as people have them.
            with tempfile.TemporaryDirectory(prefix="wax é ") as folder:
                what(Path(packages).resolve(), Path(folder))
            print(f"{what.__name__}: fine", flush=True)
