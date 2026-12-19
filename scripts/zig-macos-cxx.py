#!/usr/bin/env python3
"""The C++ compiler wrapper — the same thing as `zig-macos-cc.py`, for `cxx`.

    CC_TARGET=<zig-macos-cc.py> CXX_TARGET=<this script> cargo zigbuild …
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import zigmacos

if __name__ == "__main__":
    sys.exit(zigmacos.compiler_main("cxx"))
