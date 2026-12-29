# Packages

```sh
pip install cargo-zigbuild==0.25.1 ziglang==0.17.1   # only on Linux
python3 release/build.py dist
python3 release/try.py dist
```

The first command makes what people install, for computers like this one. The second installs all of it in empty
folders, without the network, and tries it. The workflow [Wax 2 packages](../../.github/workflows/v2-packages.yml)
does both on every system, and leaves the files of all of them and their checksums in one download. Neither publishes
anything.

| File | For |
| --- | --- |
| `wax-…-linux-x64.tar.gz` and so on | The programs `wax` and `wax-server` |
| `wax_memory-….whl` | `pip install`, with the library and the `wax` command |
| `waxmcp-….tgz` | `npm install`, the same for all |
| `waxmcp-linux-x64-….tgz` and so on | The `wax` command, which npm chooses for the computer |
| `wax.aar` | Android 8 and later |
| `CWax.xcframework.zip` | iPhone, iPad and Macs with an ARM processor, for the Swift package |

- On Linux, the programs contain all they need and run on every version. The Python package is made twice: for
  systems with glibc 2.17 or later, and for those with musl, such as Alpine.
- On a Mac, they need macOS 14, and are made for both kinds of processor.
- On Windows, they need no other library.

`licenses.py` gathers the licenses of everything inside, which go with each package, and fails if one of them asks for
more than to be named. The same file is in what [`web/build.sh`](../web/build.sh) makes. The version is the one in `Cargo.toml`. `node/package.json` and `python/pyproject.toml` have to
say the same, or `build.py` stops.

## To publish them

- The names of all packages have to be yours first, also `waxmcp-linux-x64` and the others for one kind of computer.
  Whoever has one of those names has a program that `npm install waxmcp` puts on such computers.
- Publish those on npm before `waxmcp` itself. As long as one is missing, some package managers refuse to install, and
  npm installs a `waxmcp` that does nothing on those computers.
- With `npm publish --tag next`, people get a version for trying only if they ask for it.
- A Mac refuses programs that came through a browser and are neither signed nor known to Apple. What `curl`, pip and npm
  bring is not affected.
