"""Puts the library and the wax command, which cargo has built, into the wheel."""

import os
import re
import struct
import sys
import sysconfig
from pathlib import Path

from hatchling.builders.hooks.plugin.interface import BuildHookInterface

LIBRARY = {"win32": "wax_ffi.dll", "darwin": "libwax_ffi.dylib"}.get(sys.platform, "libwax_ffi.so")
COMMAND = "wax.exe" if sys.platform == "win32" else "wax"


class CustomBuildHook(BuildHookInterface):
    def initialize(self, version, build_data):
        if version == "editable":
            return
        root = Path(self.root).parent
        built = Path(os.environ.get("WAX_BUILT", root / "target/release"))
        files = [built / LIBRARY, built / COMMAND]
        for file in files:
            if not file.exists():
                raise SystemExit(f"{file} is missing. Build it with: cargo build --release")
        build_data["pure_python"] = False
        build_data["tag"] = f"py3-none-{os.environ.get('WAX_PLATFORM') or platform(files)}"
        build_data["force_include"][str(files[0])] = f"wax/{LIBRARY}"
        build_data["shared_scripts"][str(files[1])] = COMMAND


def platform(files):
    """The name that pip has for the computers that these files run on."""
    if sys.platform == "darwin":
        return for_mac([f.read_bytes() for f in files])
    name = re.sub(r"[-.]", "_", sysconfig.get_platform())
    if not sys.platform.startswith("linux"):
        return name
    # They need the C library of at least the newest version that they mention.
    versions = [v for f in files for v in re.findall(rb"GLIBC_2\.(\d+)", f.read_bytes())]
    return name.replace("linux", f"manylinux_2_{max(map(int, versions), default=17)}", 1)


def for_mac(files):
    """Python itself may run on more kinds of Mac than these files, which say what they are for."""
    kinds, versions = set(), []
    for file in files:
        magic, kind, _, _, commands = struct.unpack_from("<5I", file)
        if magic != 0xFEEDFACF:
            raise SystemExit("These files are not for one kind of Mac. Say with WAX_PLATFORM what they are for.")
        kinds.add({0x0100_0007: "x86_64", 0x0100_000C: "arm64"}[kind])
        at = 32
        for _ in range(commands):
            command, size, first, second = struct.unpack_from("<4I", file, at)
            # The oldest system that it runs on is in LC_BUILD_VERSION, or in LC_VERSION_MIN_MACOSX.
            if oldest := {0x32: second, 0x24: first}.get(command):
                versions.append((oldest >> 16, oldest >> 8 & 0xFF))
            at += size
    [kind], (major, minor) = kinds, max(versions)
    # Since macOS 11, pip only looks at the first number.
    return f"macosx_{major}_{minor if major == 10 else 0}_{kind}"
