#!/bin/sh
# Build a macOS binary from a Linux machine.
#
# **Why** — the macOS runners are scarce: one waited thirteen hours for one,
# and a release that waits for that is a release that happens next week.
#
# **What this needs** — a Linux box with zig and cargo-zigbuild, and nothing
# from Apple: zig carries the macOS headers and `libSystem.tbd`, and
# `scripts/macos-frameworks` carries the three framework stubs the binary
# links (they are written by `scripts/macos-frameworks/make-stubs.py` — not
# one byte of Apple's SDK is in this repository).
#
# **What this cannot do** — run what it builds. The result has to be checked
# on a Mac.
#
#     ./scripts/macos-cross-build.sh aarch64-apple-darwin
set -eu

TARGET="${1:?usage: macos-cross-build.sh <apple target>}"
shift
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
STUBS="$ROOT/scripts/macos-frameworks"

case "$TARGET" in
  aarch64-apple-darwin | x86_64-apple-darwin) ;;
  *) echo "not an Apple target: $TARGET" >&2; exit 1 ;;
esac

# The linker has to find the frameworks and the Objective-C runtime in our
# stubs (`-F` for the frameworks, `-L` and `-lobjc` for the runtime).
#
# **The build machine's paths are not in the binary** — the panic locations
# carry the source path, and that path is the build machine's home
# directory.
export RUSTFLAGS="${RUSTFLAGS:-} -C link-arg=-F$STUBS -C link-arg=-L$STUBS -C link-arg=-lobjc --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}/registry=/cargo --remap-path-prefix=$ROOT=/src"

# **The C++ half needs its own** — the compiler writes the source path into
# the assert messages, and that path is the build machine's home directory.
export CFLAGS="${CFLAGS:-} -ffile-prefix-map=$ROOT=."
export CXXFLAGS="${CXXFLAGS:-} -ffile-prefix-map=$ROOT=."

# The linker wrapper: zig's driver splits a `-Wl,` list on commas, and rustc
# hands it `-Wl,-force_load <archive>` and `-Wl,-dead_strip`.
TRIPLE="$(echo "$TARGET" | tr '[:lower:]-' '[:upper:]_')"

# **Only this target's linker** — the wrapper refuses to guess when two
# architectures are set up at once.
OTHER=""
case "$TARGET" in
  aarch64-apple-darwin) OTHER=X86_64_APPLE_DARWIN ;;
  x86_64-apple-darwin) OTHER=AARCH64_APPLE_DARWIN ;;
esac
UNSET=""
[ -n "$OTHER" ] && UNSET="-u CARGO_TARGET_${OTHER}_LINKER"

# The compilers: the `cc` crate passes the target the way Apple's clang wants
# it (`--target=arm64-apple-macosx`) and zig does not parse that. Both
# spellings of the variable are set, because `cargo-zigbuild` sets one of them
# itself and the `cc` crate looks those up before `CC_TARGET` — and `sh` will
# not export a name with a dash in it, so `env` carries them.
DASHED="$(echo "$TARGET" | tr '[:upper:]' '[:lower:]')"
UNDERSCORED="$(echo "$DASHED" | tr '-' '_')"

cd "$ROOT"
exec env $UNSET \
  "CC_${DASHED}=$ROOT/scripts/zig-macos-cc.py" \
  "CC_${UNDERSCORED}=$ROOT/scripts/zig-macos-cc.py" \
  "CXX_${DASHED}=$ROOT/scripts/zig-macos-cxx.py" \
  "CXX_${UNDERSCORED}=$ROOT/scripts/zig-macos-cxx.py" \
  "CC_TARGET=$ROOT/scripts/zig-macos-cc.py" \
  "CXX_TARGET=$ROOT/scripts/zig-macos-cxx.py" \
  "CARGO_TARGET_${TRIPLE}_LINKER=$ROOT/scripts/zig-macos-linker.py" \
  "ZIG_LINK_TARGET=$TARGET" \
  cargo zigbuild --release --target "$TARGET" --bin dudb "$@"
