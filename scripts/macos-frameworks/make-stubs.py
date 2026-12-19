#!/usr/bin/env python3
"""Write the library stubs a macOS cross-build needs.

**Why these exist.** Zig ships the macOS headers and `libSystem.tbd`, but not the
framework stubs — so a macOS binary built on a Linux machine has nothing to link
`Security`, `CoreFoundation` and `SystemConfiguration` against, and nothing to
resolve the Objective-C runtime against. Those are wanted by the **Rust half**
(`rustls-native-certs` for the system trust store, `iana-time-zone` for the local
time zone, `whoami` for the default user name), not by DuckDB.

**What they are.** A `.tbd` file is a list of the symbols a library exports. What
the product needs from those libraries is a few hundred names, and a stub that
lists them is all the linker wants.

**Read them out of a zig-built binary.** Not out of an Apple-built one: Apple's
linker drops the references of the code it strips, and zig's linker does not (it
resolves them and records them in the import table). The zig build is the one
that has to link on the Linux builder, so the zig build is what the stubs have to
satisfy.

**How to regenerate them** after a dependency change:

    python3 scripts/macos-frameworks/make-stubs.py \\
      target/cross/mac-arm64/aarch64-apple-darwin/release/sumimi

The binary has to be a **macOS** one, and it has to be built by zig.
"""

import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

# The frameworks, and the one plain library, with the paths the real ones live at.
FRAMEWORKS = {
    "CoreFoundation": "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
    "Security": "/System/Library/Frameworks/Security.framework/Versions/A/Security",
    "SystemConfiguration": "/System/Library/Frameworks/SystemConfiguration.framework/Versions/A/SystemConfiguration",
}

# The Objective-C runtime is not a framework: it is `/usr/lib/libobjc.A.dylib`,
# and it is **not** exported by CoreFoundation (checked against the real
# framework), so it needs a stub of its own.
OBJC = {
    "libobjc": "/usr/lib/libobjc.A.dylib",
}

IMPORTS = re.compile(r"(_[A-Za-z0-9_]+)\s+\(from ([\w.]+)\)")

HEADER = """\
# A stub for {name}, written by scripts/macos-frameworks/make-stubs.py.
#
# It lists the {count} symbols this product imports from the library, so that a
# macOS binary can be linked on a machine that has no Apple SDK. The library
# itself is on every Mac; this file only tells the linker what is in it.
"""


def imports_of(binary):
    """The symbols the binary imports, per library."""
    out = subprocess.run(
        ["dyld_info", "-imports", binary], capture_output=True, text=True
    ).stdout
    found = {name: set() for name in FRAMEWORKS}
    found.update({name: set() for name in OBJC})
    for line in out.splitlines():
        match = IMPORTS.search(line)
        if not match:
            continue
        symbol, source = match.group(1), match.group(2)
        if source in found:
            found[source].add(symbol)
    return found


def stub_text(name, install_name, symbols):
    body = ",\n                       ".join(sorted(symbols))
    return (
        HEADER.format(name=name, count=len(symbols))
        + f"""--- !tapi-tbd
tbd-version:     4
targets:         [ x86_64-macos, arm64-macos, arm64e-macos ]
install-name:    '{install_name}'
exports:
  - targets:     [ x86_64-macos, arm64-macos, arm64e-macos ]
    symbols:     [ {body} ]
"""
    )


def main():
    binaries = sys.argv[1:]
    if not binaries:
        print(__doc__)
        return 1
    symbols = {name: set() for name in FRAMEWORKS}
    symbols.update({name: set() for name in OBJC})
    for binary in binaries:
        for name, found in imports_of(binary).items():
            symbols[name] |= found
    for name, install_name in FRAMEWORKS.items():
        directory = os.path.join(HERE, f"{name}.framework")
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, f"{name}.tbd")
        with open(path, "w") as fh:
            fh.write(stub_text(name, install_name, symbols[name]))
        print(f"{name:20} {len(symbols[name]):3} symbols → {os.path.relpath(path, os.getcwd())}")
    for name, install_name in OBJC.items():
        path = os.path.join(HERE, f"{name}.tbd")
        with open(path, "w") as fh:
            fh.write(stub_text(name, install_name, symbols[name]))
        print(f"{name:20} {len(symbols[name]):3} symbols → {os.path.relpath(path, os.getcwd())}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
