"""Makes what people install, for computers like this one: the programs, the Python package and the Node packages.

    python3 release/build.py <folder>

It needs Rust, npm, and pip. On Linux also zig, which makes files that run on older systems than this one:

    pip install cargo-zigbuild==0.25.1 ziglang==0.17.1
"""

import gzip
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import licenses  # noqa: E402

HERE = Path(__file__).resolve().parent.parent
CPU = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64", "amd64": "x86_64"}[platform.machine().lower()]
NODE_CPU = {"aarch64": "arm64", "x86_64": "x64"}
# The oldest macOS that the Swift package is for.
MACOS = "14.0"


def run(*args, cwd=HERE, **env):
    print("$", *args, flush=True)
    # On Windows, npm is a script.
    program = shutil.which(str(args[0]))
    subprocess.run(
        [program, *map(str, args[1:])], cwd=cwd, check=True, env=os.environ | {k: str(v) for k, v in env.items()}
    )


def cargo(target, *packages, tool="build", folder="target", **env):
    """Builds, and says where."""
    only = [a for p in packages for a in ("--package", p)]
    run("cargo", tool, "--release", "--locked", *only, "--target", target, "--target-dir", HERE / folder, **env)
    return HERE / folder / re.sub(r"\.\d+\.\d+$", "", target) / "release"


def version():
    """The version, which the packages of Python and Node have to say too."""
    of = re.search(r'^version = "(.+)"', (HERE / "Cargo.toml").read_text("utf-8"), re.M)[1]
    # Python writes 2.0.0-alpha.1 as 2.0.0a1.
    python = re.sub(r"-(a|b|r)\w*\.(\d+)", lambda m: {"r": "rc"}.get(m[1], m[1]) + m[2], of)
    said = {
        "node/package.json": (json.loads((HERE / "node/package.json").read_text("utf-8"))["version"], of),
        "python/pyproject.toml": (
            re.search(r'^version = "(.+)"', (HERE / "python/pyproject.toml").read_text("utf-8"), re.M)[1],
            python,
        ),
    }
    for file, (is_, should) in said.items():
        if is_ != should:
            raise SystemExit(f"{file} says version {is_}, but it is {should}.")
    return of


def archive(out, name, files):
    """One folder with the files, always the same for the same files."""
    if sys.platform == "win32":
        with zipfile.ZipFile(out / f"{name}.zip", "w", zipfile.ZIP_DEFLATED) as zip:
            for file in files:
                zip.writestr(zipfile.ZipInfo(f"{name}/{file.name}"), file.read_bytes(), zipfile.ZIP_DEFLATED)
        return
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w") as tar:
        for file in files:
            info = tarfile.TarInfo(f"{name}/{file.name}")
            info.size, info.mode = file.stat().st_size, 0o755 if os.access(file, os.X_OK) else 0o644
            with file.open("rb") as f:
                tar.addfile(info, f)
    (out / f"{name}.tar.gz").write_bytes(gzip.compress(packed.getvalue(), mtime=0))


def wheel(out, library, command, texts, tag=""):
    with tempfile.TemporaryDirectory() as folder:
        source, built = Path(folder, "wax"), Path(folder, "built")
        shutil.copytree(HERE / "python", source, ignore=shutil.ignore_patterns("dist", "__pycache__", "tests"))
        built.mkdir()
        for file in (library, command):
            shutil.copy(file, built)
        for file in texts:
            shutil.copy(file, source)
        run(
            sys.executable,
            "-m",
            "pip",
            "wheel",
            "--quiet",
            "--no-deps",
            "--wheel-dir",
            out,
            source,
            WAX_BUILT=built,
            WAX_PLATFORM=tag,
        )


def main(folder):
    out, v = Path(folder).resolve(), version()
    out.mkdir(parents=True, exist_ok=True)
    programs, all = ("wax-cli", "wax-server"), ("wax-cli", "wax-server", "wax-ffi")
    # The system and the processor, as the archives and as Node call them, the target, and the wheels: where the library is, and
    # for which computers, if the files do not say that themselves.
    if sys.platform == "linux":
        # The programs contain all they need, so they run on every Linux. A library uses what the program that loads it uses.
        alone = f"{CPU}-unknown-linux-musl"
        shared = cargo(
            alone, "wax-ffi", tool="zigbuild", folder="target/shared", RUSTFLAGS="-C target-feature=-crt-static"
        )
        usual = cargo(f"{CPU}-unknown-linux-gnu.2.17", "wax-ffi", tool="zigbuild")
        wheels = [(usual, f"manylinux_2_17_{CPU}"), (shared, f"musllinux_1_2_{CPU}")]
        kinds = [("linux", "linux", CPU, alone, cargo(alone, *programs, tool="zigbuild"), wheels)]
    elif sys.platform == "darwin":
        kinds = []
        for cpu in ("aarch64", "x86_64"):
            target = f"{cpu}-apple-darwin"
            built = cargo(target, *all, MACOSX_DEPLOYMENT_TARGET=MACOS)
            kinds.append(("macos", "darwin", cpu, target, built, [(built, "")]))
    else:
        target = f"{CPU}-pc-windows-msvc"
        built = cargo(target, *all)
        kinds = [("windows", "win32", CPU, target, built, [(built, "")])]

    exe = ".exe" if sys.platform == "win32" else ""
    library = {"win32": "wax_ffi.dll", "darwin": "libwax_ffi.dylib"}.get(sys.platform, "libwax_ffi.so")
    for system, node_system, cpu, target, built, wheels in kinds:
        with tempfile.TemporaryDirectory() as folder:
            texts = [Path(folder, "LICENSE"), Path(folder, "LICENSE-THIRD-PARTY.txt")]
            texts[0].write_text((HERE.parent / "LICENSE").read_text("utf-8"), "utf-8", newline="\n")
            licenses.main(target, texts[1])
            command = built / f"wax{exe}"
            archive(out, f"wax-{v}-{system}-{NODE_CPU[cpu]}", [command, built / f"wax-server{exe}", *texts])
            for place, tag in wheels:
                wheel(out, place / library, command, texts, tag)
            run(
                "node",
                "scripts/pack.js",
                out,
                f"{node_system}-{NODE_CPU[cpu]}",
                *texts,
                cwd=HERE / "node",
                WAX_COMMAND=command,
            )
    for file in sorted(out.iterdir()):
        print(f"{file.stat().st_size / 1e6:6.1f} MB  {file.name}")


if __name__ == "__main__":
    main(*sys.argv[1:])
