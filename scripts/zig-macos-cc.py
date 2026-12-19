#!/usr/bin/env python3
"""The C compiler wrapper that makes zig compile for an Apple target.

**Why this exists.** The `cc` crate passes the target the way Apple's clang
wants it (`--target=arm64-apple-macosx`), and **zig does not parse that**
(zig knows `aarch64-macos`). On a Mac it never shows up: the build is native,
so the `cc` crate passes no target at all and the generated script's own
`-target` applies. Cross-building from a Linux machine it is fatal — every C++
file dies with a SIGABRT and no error message.

**What it does.** It drops the target the `cc` crate passes, so the generated
script's `-target aarch64-macos-none` is the one that applies — the same
target the native build uses.

    CC_TARGET=<this script> CXX_TARGET=<zig-macos-cxx.py> cargo zigbuild …
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import zigmacos

if __name__ == "__main__":
    sys.exit(zigmacos.compiler_main("cc"))
