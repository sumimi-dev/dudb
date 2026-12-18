#!/usr/bin/env bash
# **The prebuilt DuckDB** — compile it once, publish it, and let everybody
# else link it.
#
#   scripts/harvest-duckdb.sh <out-dir> [cc|cmake]
#
# Compiling DuckDB's amalgamation is 91% to 95% of a product build (measured:
# 11.5 to 20.8 minutes per target in sumimi's release CI, 2m24s on a
# 16-core Mac). This script compiles it **once per target** and packages it,
# so that a product can link it instead of compiling it again.
#
# **Two ways to build it:**
#
#   `cc`     the amalgamation the `duckdb` crate compiles — dudb's own build
#            does it (the same crate, the same features: `parquet` and `json`
#            are in there, and `core_functions` always is)
#   `cmake`  DuckDB's own build — **the only way to have httpfs inside**: the
#            extension is not in the source tree (it lives in its own
#            repository), and the amalgamation has no room for it
#
# What it does:
#
#   1. **compiles DuckDB**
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

# **The way** — `cc` is the amalgamation, `cmake` is DuckDB's own build.
mode="${2:-cc}"

# The header of a DuckDB build, the version it was compiled from, and what is
# inside it.
version=""
target=""
final_name=""
MSVC=""
OPENSSL_ROOT="${OPENSSL_ROOT:-/usr}"
CURL_ROOT="${CURL_ROOT:-/usr}"
work=""

# **One archive** — the library and the registration of the statically linked
# extensions go into one file (see the note at the top).
stage_library() {
  local main="$1"
  shift
  if [[ "$target" == *windows* ]]; then
    # **MSVC's librarian** — it takes the libraries and writes one out.
    # **The dash form** — Git Bash turns an argument that starts with a slash
    # into a Windows path (`/NOLOGO` becomes `C:\Program Files\Git\NOLOGO`).
    MSYS2_ARG_CONV_EXCL='*' "$MSVC/lib.exe" -NOLOGO -OUT:"$work/$final_name" "$main" "$@"
    return
  fi
  cp "$main" "$work/$final_name"
  local extra
  for extra in "$@"; do
    mkdir -p "$work/extract"
    (
      cd "$work/extract"
      ar -x "$extra"
      ar -r "../$final_name" ./*.o
    )
    rm -rf "$work/extract"
  done
}

# **The package** — the library, the header, the version, and what is inside.
write_package() {
  local header
  header="$(find "$repo/target/duckdb-sources" -name duckdb.h -print0 2>/dev/null \
    | xargs -0 ls -t 2>/dev/null | head -1 || true)"
  if [[ -n "$header" ]]; then
    cp "$header" "$work/duckdb.h"
  fi

  echo "$version" > "$work/version.txt"
  # **What is inside** — the extensions that were compiled in. The product
  # reads this to know what it can do without downloading anything.
  {
    echo "core_functions"
    echo "parquet"
    echo "json"
    if [[ "$mode" == "cmake" ]]; then
      echo "httpfs"
    fi
  } > "$work/features.txt"

  mkdir -p "$out"
  package="$out/duckdb-$version-$target.tar.xz"
  tar cJf "$package" -C "$work" .
  echo "packaged $package:"
  ls -la "$work" | sed 's/^/  /'
}

# **DuckDB's own build** — the one that can have httpfs inside.
#
# The source is the release tarball: the amalgamation the `duckdb` crate uses
# does not carry the extensions that live in their own repositories, and
# httpfs is one of them.
#
# **The extension is asked for in the local config** — that file is what
# DuckDB's build reads for the extensions to fetch and to link statically.
build_with_cmake() {
  local src="$work/duckdb-src"

  echo "fetching the DuckDB $version source"
  curl -fsSL --retry 3 --connect-timeout 30 --max-time 900 \
    -o "$work/duckdb.tar.gz" \
    "https://github.com/duckdb/duckdb/archive/refs/tags/v$version.tar.gz"
  tar xzf "$work/duckdb.tar.gz" -C "$work"
  mv "$work/duckdb-$version" "$src"

  cat > "$src/extension/extension_config_local.cmake" <<'EOF'
# **httpfs** — the extension that reads https and s3. It is not in the tree;
# it lives in its own repository, and this file is what asks for it.
#
# The repository and the commit are the ones DuckDB's own release builds
# use for this version ⇒ ⇒ ⇒ so the extension is the one that belongs to
# this DuckDB ⇒ ⇒ ⇒. Without them the build looks for a directory in the
# tree and does not find one.
duckdb_extension_load(httpfs
    GIT_URL https://github.com/duckdb/duckdb-httpfs
    GIT_TAG f71cfdb4bff85b9e15b1f3b842d9aa395aff0167
)
duckdb_extension_statically_link(httpfs)
EOF

  echo "configuring"
  cmake -S "$src" -B "$work/cmake" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_UNITTESTS=OFF \
    -DBUILD_SHELL=OFF \
    -DBUILD_BENCHMARKS=OFF \
    -DENABLE_SANITIZER=OFF \
    -DEXTENSION_STATIC_BUILD=1 \
    -DOPENSSL_USE_STATIC_LIBS=ON \
    -DCURL_STATIC_LIBS=ON \
    -DOPENSSL_ROOT_DIR="$OPENSSL_ROOT" \
    -DCURL_ROOT_DIR="$CURL_ROOT"
  echo "building — this is the slow part"
  cmake --build "$work/cmake" -j"$(nproc 2>/dev/null || echo 4)" --target duckdb_static
}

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

# **The real tools on Windows.** Git Bash has a `link` of its own — a
# coreutils program — and it is on the PATH first, so the build would call
# that one instead of the Microsoft's. Visual Studio knows where its tools
# are, and it says so.
if [[ "$target" == *windows* ]]; then
  vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
  if [[ -x "$vswhere" ]]; then
    MSVC="$("$vswhere" -latest -products '*' -find 'VC/Tools/MSVC/*/bin/Hostx64/x64' 2>/dev/null | head -1)"
  fi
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

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "compiling DuckDB $version for $target — this is the slow part"

if [[ "$mode" == "cmake" ]]; then
  build_with_cmake
  # **The cmake build's own output** — the library, and the loader that
  # registers the statically linked extensions (httpfs among them).
  lib="$(find "$work/cmake" -name "$final_name" -type f -print0 \
    | xargs -0 -r ls -t 2>/dev/null | head -1)"
  loader="$(find "$work/cmake" -name "*static_extension_loader*.a" -type f -print0 \
    | xargs -0 -r ls -t 2>/dev/null | head -1)"
  if [[ -z "$lib" ]]; then
    echo "the cmake build did not make the library" >&2
    exit 1
  fi
  stage_library "$lib" ${loader:+"$loader"}
  write_package
  exit 0
fi

cargo build --release --lib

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

stage_library "$lib" "$outdir/$registration_name"
write_package
