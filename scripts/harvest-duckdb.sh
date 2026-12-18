#!/usr/bin/env bash
# **The prebuilt DuckDB** — compile it once, publish it, and let everybody
# else link it.
#
#   scripts/harvest-duckdb.sh <out-dir>
#
# Compiling DuckDB's amalgamation is 91% to 95% of a product build (measured:
# 11.5 to 20.8 minutes per target in sumimi's release CI, 2m24s on a
# 16-core Mac). This script compiles it **once per target** and packages it,
# so that a product can link it instead of compiling it again.
#
# What it does:
#
#   1. **compiles DuckDB** — dudb's own build does it (the same crate, the
#      same features: `parquet` and `json` are in there, and `core_functions`
#      always is)
#   2. **takes the library out** of the build directory
#   3. **merges the registration archive into it** — the one that registers the
#      statically linked extensions. The linker pulls a member out of an
#      archive only when something asks for it, and nothing asks for the
#      registration ⇒ ⇒ ⇒ so it has to be forced in ⇒ ⇒ ⇒ and forcing it in
#      after the library has been processed leaves its own references
#      unresolved ⇒ ⇒ ⇒ one archive with the whole-archive flag on it has
#      neither problem ⇒ ⇒ ⇒
#   4. **writes the version** the library was compiled from — an extension is
#      built for one DuckDB version, and the product has to know which
#
# The package is a tarball: `libduckdb_static.a`, `duckdb.h`, `version.txt`
# and `features.txt`.

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?the directory the package goes into}"

cd "$repo"

# **The version** — the crate's version encodes DuckDB's (1.20001.0 is 2.0.1).
encoded="$(awk '/^name = "libduckdb-sys"/{getline; print $3}' Cargo.lock | tr -d '"')"
if [[ -z "$encoded" ]]; then
  echo "the lock file does not say which libduckdb-sys this is" >&2
  exit 1
fi
version="$(python3 - "$encoded" <<'PY'
import sys
encoded = int(sys.argv[1].split('.')[1])
print(f"{encoded // 10000}.{(encoded // 100) % 100}.{encoded % 100}")
PY
)"

# **The target** — the host, because the package is built on the machine that
# will run it: the compiler has to match the platform the official extensions
# are built with (libc++ on macOS, libstdc++ on Linux, MSVC on Windows).
target="$(rustc -vV | awk '/^host:/{print $2}')"

# **The real tools on Windows.** Git Bash has a `link` of its own — a
# coreutils program — and it is on the PATH first, so the build would call
# that one instead of the Microsoft's. The Microsoft directory is the one
# that has both `link.exe` and `lib.exe`.
MSVC=""
if [[ "$target" == *windows* ]]; then
  # **Where the tools are** — Visual Studio knows, and it is the same answer
  # the developer command prompt gives.
  vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
  if [[ -x "$vswhere" ]]; then
    MSVC="$("$vswhere" -latest -products '*' -find 'VC/Tools/MSVC/*/bin/Hostx64/x64' 2>/dev/null | head -1)"
  fi
  # **Or where the PATH says** — the directory that has both `link.exe` and
  # `lib.exe` is the Microsoft one (Git Bash has a `link` of its own).
  if [[ -z "$MSVC" ]]; then
    for dir in $(echo "$PATH" | tr ':' '\n'); do
      if [[ -f "$dir/link.exe" && -f "$dir/lib.exe" ]]; then
        MSVC="$dir"
        break
      fi
    done
  fi
  if [[ -z "$MSVC" ]]; then
    echo "the MSVC tools are not on the PATH — the Windows image has them in the developer command prompt" >&2
    exit 1
  fi
  echo "the MSVC tools are in $MSVC"
  triple="$(echo "$target" | tr '[:lower:]-' '[:upper:]_')"
  export "CARGO_TARGET_${triple}_LINKER=$MSVC/link.exe"
fi

echo "compiling DuckDB $version for $target — this is the slow part"
cargo build --release --lib

# **The platform's names.** The `cc` crate writes `libduckdb.a` on unix and
# `duckdb.lib` on MSVC, and the linker looks for `libduckdb_static.a` and
# `duckdb_static.lib` respectively.
if [[ "$target" == *windows* ]]; then
  library_name="duckdb.lib"
  registration_name="duckdb_static_extension_autoregister.lib"
  final_name="duckdb_static.lib"
else
  library_name="libduckdb.a"
  registration_name="libduckdb_static_extension_autoregister.a"
  final_name="libduckdb_static.a"
fi

# **The library** — the newest one the build made. The loop is not a pipe on
# purpose: `xargs` runs its command once with nothing to do, and then the
# script would copy the current directory.
find_library() {
  local newest=""
  while IFS= read -r -d '' found; do
    if [[ -z "$newest" || "$found" -nt "$newest" ]]; then
      newest="$found"
    fi
  done < <(find "$repo/target/release/build" -path "*libduckdb-sys*/out/$library_name" -type f -print0)
  echo "$newest"
}

lib="$(find_library)"
if [[ -z "$lib" ]]; then
  # **The cache is half a cache** — it can restore the fingerprint of a build
  # without the build itself, and then cargo says everything is ready and
  # nothing is. Building again with a clean slate is the way out.
  echo "the DuckDB library is not there — the build cache is incomplete; building again" >&2
  cargo clean -p libduckdb-sys
  cargo build --release --lib
  lib="$(find_library)"
  if [[ -z "$lib" ]]; then
    echo "the DuckDB library is still not there — the build did not make one" >&2
    exit 1
  fi
fi
outdir="$(dirname "$lib")"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [[ "$target" == *windows* ]]; then
  # **MSVC's librarian** — it takes the libraries and writes one out.
  "$MSVC/lib.exe" /NOLOGO /OUT:"$work/$final_name" "$lib" "$outdir/$registration_name"
else
  cp "$lib" "$work/$final_name"
  mkdir -p "$work/extract"
  (
    cd "$work/extract"
    ar -x "$outdir/$registration_name"
    ar -r "../$final_name" ./*.o
  )
  rm -rf "$work/extract"
fi

header="$(find "$repo/target/duckdb-sources" -name duckdb.h -print0 2>/dev/null \
  | xargs -0 ls -t 2>/dev/null | head -1 || true)"
if [[ -n "$header" ]]; then
  cp "$header" "$work/duckdb.h"
fi

echo "$version" > "$work/version.txt"
# **What is inside** — the extensions that were compiled in. The product reads
# this to know whether it can read parquet without downloading anything.
cat > "$work/features.txt" <<'EOF'
core_functions
parquet
json
EOF

mkdir -p "$out"
package="$out/duckdb-$version-$target.tar.xz"
tar cJf "$package" -C "$work" .
echo "packaged $package:"
ls -la "$work" | sed 's/^/  /'
