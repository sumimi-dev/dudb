"""The bits the three zig wrappers need: where cargo-zigbuild keeps its own.

`cargo-zigbuild` generates one small shell script per target and per tool
(`zigcc-…`, `zigcxx-…`) and points the environment at them. Those scripts carry
the target in a `-target` line, so they are found by reading that line — the
cache is keyed by the toolchain's configuration, and the path is not something
to write down.

Three wrappers sit in front of them:

* `zig-macos-cc.py` and `zig-macos-cxx.py` — the compilers. The `cc` crate
  passes `--target=arm64-apple-macosx`, which **zig does not parse** (zig knows
  `aarch64-macos`); the wrapper drops it, and the generated script's own
  `-target` is the one that applies.
* `zig-macos-linker.py` — the linker. Zig's driver splits a `-Wl,` list on
  commas, and rustc hands it `-Wl,-force_load <archive>` and `-Wl,-dead_strip`.
"""

import glob
import os
import platform
import re

# The wrapper cargo-zigbuild generates. It lives in the platform's cache
# directory — `~/Library/Caches` on macOS and `$XDG_CACHE_HOME` (or `~/.cache`)
# on Linux — so both are searched.
CACHES = [
    os.path.expanduser("~/Library/Caches/cargo-zigbuild"),
    os.path.join(
        os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/.cache")),
        "cargo-zigbuild",
    ),
]

# The zig target each generated wrapper carries.
TARGET_IN_WRAPPER = re.compile(r"-target\s+(\S+)")

# The environment variable cargo reads the linker from, e.g.
# `CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER`. The linker inherits it, so it says
# which target the link is for.
LINKER_ENV = re.compile(r"^CARGO_TARGET_(.+)_LINKER$")

ARCHES = ("aarch64", "x86_64")


def arch_of(triple):
    """`x86_64-apple-darwin` and `x86_64_macos` both mean `x86_64`."""
    t = triple.lower().replace("-", "_")
    for arch in ARCHES:
        if t == arch or t.startswith(arch + "_"):
            return arch
    return t.split("_")[0]


def wanted_arch():
    """The architecture the build is for: `aarch64` or `x86_64`.

    `ZIG_LINK_TARGET` wins; then the `CARGO_TARGET_<triple>_LINKER` that is in the
    environment (which is how a cross build says which one it wants); then this
    machine's own architecture.
    """
    asked = os.environ.get("ZIG_LINK_TARGET")
    if asked:
        return arch_of(asked)
    named = {
        arch_of(match.group(1))
        for key, value in os.environ.items()
        if (match := LINKER_ENV.match(key)) and "zig-macos" in value
    }
    if len(named) == 1:
        return named.pop()
    if len(named) > 1:
        print(
            "several targets are set up for this linker: "
            + ", ".join(sorted(named))
            + "\nset ZIG_LINK_TARGET to the one this build wants",
            file=__import__("sys").stderr,
        )
        __import__("sys").exit(1)
    return "aarch64" if platform.machine() == "arm64" else "x86_64"


def inner_wrapper(arch, kind="cc"):
    """The wrapper cargo-zigbuild generated for this architecture.

    `kind` is `cc` (the C driver, which is also the linker) or `cxx` (the C++
    driver).
    """
    pattern = "zigcxx-*.sh" if kind == "cxx" else "zigcc-*.sh"
    found = []
    for cache in CACHES:
        for path in glob.glob(os.path.join(cache, "*", "wrappers", "*", pattern)):
            with open(path) as fh:
                match = TARGET_IN_WRAPPER.search(fh.read())
            if match and arch_of(match.group(1)) == arch and "macos" in match.group(1):
                found.append(path)
    if not found:
        return None
    return max(found, key=os.path.getmtime)


def trace(args):
    """Print what is being passed on, when `ZIG_MACOS_LINKER_TRACE` is set."""
    if os.environ.get("ZIG_MACOS_LINKER_TRACE"):
        print("zig-macos: " + " ".join(args), file=__import__("sys").stderr)


def drop_target(args):
    """Drop the target the `cc` crate passes.

    It passes it the way Apple's clang wants it (`--target=arm64-apple-macosx`),
    and **zig does not parse that** — zig knows `aarch64-macos`. The generated
    wrapper carries the right target in its own `-target` line, so the one the
    `cc` crate passes is dropped.
    """
    out = []
    skip = False
    for arg in args:
        if skip:
            skip = False
            continue
        if arg in ("--target", "-target"):
            skip = True
            continue
        if arg.startswith("--target=") or arg.startswith("-target="):
            continue
        out.append(arg)
    return out


def compiler_main(kind):
    """The compiler wrapper: `kind` is `cc` or `cxx`."""
    import subprocess
    import sys

    arch = wanted_arch()
    inner = inner_wrapper(arch, kind)
    if inner is None:
        print(
            f"no {kind} wrapper from cargo-zigbuild was found for {arch}\n"
            "run a zigbuild for that target once, then try again",
            file=sys.stderr,
        )
        return 1
    args = drop_target(sys.argv[1:])
    trace(args)
    return subprocess.run([inner] + args).returncode
