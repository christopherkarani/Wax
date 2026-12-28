"""Puts the library and the wax command, which cargo has built, into the wheel."""

import os
import re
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
    name = re.sub(r"[-.]", "_", sysconfig.get_platform())
    if not sys.platform.startswith("linux"):
        return name
    # They need the C library of at least the newest version that they mention.
    versions = [v for f in files for v in re.findall(rb"GLIBC_2\.(\d+)", f.read_bytes())]
    return name.replace("linux", f"manylinux_2_{max(map(int, versions), default=17)}", 1)
