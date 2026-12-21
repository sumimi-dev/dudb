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
#   2. **takes the pieces out** of the build directory — the library, the
#      extensions that are compiled in, the capabilities DuckDB builds, and
#      the loader that registers them
#   3. **merges them into one archive** — the linker pulls a member out of an
#      archive only when something asks for it, and nothing asks for the
#      registration ⇒ ⇒ ⇒ so it has to be forced in ⇒ ⇒ ⇒ and forcing it in
#      after the library has been processed leaves its own references
#      unresolved ⇒ ⇒ ⇒ one archive with the whole-archive flag on it has
#      neither problem ⇒ ⇒ ⇒
#   4. **writes the version** the library was compiled from — an extension is
#      built for one DuckDB version, and the product has to know which
#
# The package is a tarball: `libduckdb_static.a`, `duckdb.h`, `version.txt`
# and `features.txt`. The cmake build also needs the TLS libraries httpfs
# reads https through ⇒ ⇒ ⇒ those are in `deps/`, and `link.txt` says what
# the product has to link after the library.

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
pkg=""

# **The name** — the cmake build has httpfs inside and the amalgamation does
# not, so the two packages have different names on the same release.
package_suffix=""

# **What is inside** — the extensions that are compiled in.
features=()

# **The ones the cmake build compiled in** — the loader says which.
compiled_in=""

# **The TLS libraries** — what the product has to link after the library: the
# name, and `:static` when the archive that travels with the package is the
# one to use.
link_lines=()

# **Which libraries travel with the package** — the product is one file to
# deploy, so the TLS libraries are static and the rest are the platform's.
#
# **On macOS** the whole closure travels: the shared ones are Homebrew's,
# and a customer does not have Homebrew.
#
# **On Linux** the closure is the platform's: every distribution has
# libnghttp2, libidn2, libpsl, libbrotli, libzstd, zlib and libgssapi_krb5,
# and carrying them makes the package much bigger for nothing.
#
# **The environment has the last word** — `DUDB_STATIC_LIBS` with the names
# separated by spaces, or `all` for every name that has an archive.
static_libs="${DUDB_STATIC_LIBS:-}"
static_all=0

# **Where to look for them** — the directories the product's link has to be
# told about.
link_search=()

# **The flags the link needs on top** — the architecture of the target, when
# it is not the machine's own (a Mac can build for the other architecture of
# its own platform, and Rosetta runs it).
link_extra=()

# **The archives that travel with the package** — the TLS libraries.
deps=""

# **A path the MSVC tools understand** — they are native programs, and the
# paths Git Bash gives them (`/d/a/dudb/…`) they read as options ⇒ ⇒ ⇒ and
# ignore them ⇒ ⇒ ⇒ so the path has to be turned into a Windows one first.
win_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    echo "$1"
  fi
}

# **The debug information** — nobody needs it in a release, and on Windows it
# is most of the archive: the .lib of the amalgamation is a gigabyte with
# MSVC's debug records in it.
#
# **The size is printed** — what the strip did is a number, not a promise.
strip_library() {
  local archive="$1"
  local before after
  before="$(wc -c < "$archive")"
  case "$target" in
    *windows*)
      # **LLVM's strip** — MSVC's own tools do not strip an archive.
      local tool=""
      local dir
      # **Its own** — a loop variable is the caller's variable until the
      # function returns, and the caller may be using the name.
      local dir
      for dir in "$HOME"/.rustup/toolchains/*/lib/rustlib/*/bin; do
        if [[ -x "$dir/llvm-strip.exe" ]]; then
          tool="$dir/llvm-strip.exe"
          break
        fi
      done
      if [[ -z "$tool" ]]; then
        echo "  there is no llvm-strip here — the archive keeps its debug information"
        return 0
      fi
      "$tool" --strip-debug "$archive" || return 0
      ;;
    *apple*) strip -S "$archive" || return 0 ;;
    *) strip --strip-debug "$archive" || return 0 ;;
  esac
  after="$(wc -c < "$archive")"
  echo "  the debug information is gone: $before to $after bytes"
}

# **The archive in the format the platform's linker reads.**
#
# **On macOS that is the format Apple's `ar` writes**, and the one Linux's
# `ar` does not: the member that holds the long names is read as if it were
# an object file ("archive member '//' not a mach-o file"), and rustc
# refuses the archive outright ("unknown cpu architecture" — it parses the
# members to work out the dependencies).
#
# **LLVM's archiver writes it** (`--format=darwin`) ✓ — so the archive is
# unpacked and packed again ✓.
to_darwin_archive() {
  local archive="$1"
  local ar=""
  local dir
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in "$HOME"/.rustup/toolchains/*/lib/rustlib/*/bin; do
    if [[ -x "$dir/llvm-ar" ]]; then
      ar="$dir/llvm-ar"
      break
    fi
  done
  if [[ -z "$ar" ]]; then
    echo "  there is no llvm-ar here — the archive stays in GNU's format"
    return 0
  fi
  local staging="$work/darwin"
  local before after
  before="$(wc -c < "$archive")"
  rm -rf "$staging"
  mkdir -p "$staging"
  # **Unpack and pack again** — the members keep their names (the long ones
  # among them) and the symbol table is written by the archiver.
  ( cd "$staging" && ar x "$archive" ) 2>/dev/null || true
  # **Only the objects go back in** — the old symbol table is a member like
  # any other, and packing it again would leave the archive with two of
  # them: the linker says "multiple SYMDEF member files found".
  #
  # **And the old archive goes first** — `c` means "create it if it is not
  # there", not "empty it": the members of the old one would stay.
  rm -f "$archive"
  ( cd "$staging" && "$ar" --format=darwin rcs "$archive" ./*.o )
  after="$(wc -c < "$archive")"
  echo "  the archive is in Apple's format now: $before to $after bytes"
}

# **One archive** — the pieces are unpacked and put back under names that
# cannot collide: `ar -r` replaces a member that is already in the archive,
# and two archives can have a member with the same name.
merge_into_one() {
  local out_file="$1"
  shift
  if [[ "$target" == *windows* ]]; then
    # **MSVC's librarian** — it takes the libraries and writes one out.
    # **The dash form** — Git Bash turns an argument that starts with a slash
    # into a Windows path (`/NOLOGO` becomes `C:\Program Files\Git\NOLOGO`).
    local arg
    local args=()
    for arg in "$@"; do
      args+=("$(win_path "$arg")")
    done
    MSYS2_ARG_CONV_EXCL='*' "$MSVC/lib.exe" -NOLOGO "-OUT:$(win_path "$out_file")" "${args[@]}"
    return
  fi
  local staging="$work/merge"
  rm -rf "$staging"
  mkdir -p "$staging"
  local index=0
  local src dir obj
  for src in "$@"; do
    dir="$staging/$index"
    mkdir -p "$dir"
    (
      cd "$dir"
      ar -x "$src"
    )
    for obj in "$dir"/*.o; do
      [[ -f "$obj" ]] || continue
      cp "$obj" "$staging/$(printf '%03d' "$index")-$(basename "$obj")"
    done
    index=$((index + 1))
  done
  rm -f "$out_file"
  ar -rcs "$out_file" "$staging"/*.o
}

# **The newest file with that name** — the loop is not a pipe on purpose:
# `xargs` runs its command once with nothing to do, and then the script would
# take the current directory.
find_newest() {
  local newest=""
  while IFS= read -r -d '' found; do
    if [[ -z "$newest" || "$found" -nt "$newest" ]]; then
      newest="$found"
    fi
  done < <(find "$@" -type f -print0 2>/dev/null)
  echo "$newest"
}

# **How many jobs** — the machine's cores.
jobs_count() {
  local n=""
  if command -v nproc >/dev/null 2>&1; then
    n="$(nproc)"
  elif command -v sysctl >/dev/null 2>&1; then
    n="$(sysctl -n hw.ncpu)"
  fi
  echo "${n:-4}"
}

# **Where the libraries are** — the roots' own directories, the platform's,
# Homebrew's, and the ones the TLS libraries were built with.
#
# **Homebrew's are keg-only** — the formulae that are not linked into the
# prefix live in their own directory, and the ones the TLS libraries were
# built with are the ones that have to be used.
extra_dirs=()

library_dirs() {
  local dir
  printf '%s\n' "$OPENSSL_ROOT/lib" "$CURL_ROOT/lib" \
    /usr/lib /usr/lib64 /usr/local/lib /opt/homebrew/lib
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in /usr/lib/*-linux-gnu /opt/homebrew/opt/*/lib; do
    printf '%s\n' "$dir"
  done
  if [[ ${#extra_dirs[@]} -gt 0 ]]; then
    # **Its own** — a loop variable is the caller's variable until the
    # function returns, and the caller may be using the name.
    local dir
    for dir in "${extra_dirs[@]}"; do
      printf '%s\n' "$dir"
    done
  fi
}

# **Where the archive of that library is** — the static one, if the platform
# has it. The product is one file to deploy ⇒ ⇒ ⇒ so the libraries it needs
# have to be the static ones ⇒ ⇒ ⇒ but not every platform has them.
#
# **The TLS libraries are looked for in their own root** — the headers and
# the archive have to be the same version, and the platform's own are in
# different places.
static_archive_path() {
  local lib="$1"
  local dirs=()
  case "$lib" in
    ssl | crypto)
      dirs=("$OPENSSL_ROOT/lib")
      [[ "$OPENSSL_ROOT" == "/usr" ]] && dirs+=($(library_dirs))
      ;;
    curl)
      dirs=("$CURL_ROOT/lib")
      [[ "$CURL_ROOT" == "/usr" ]] && dirs+=($(library_dirs))
      ;;
    *)
      dirs=($(library_dirs))
      ;;
  esac
  local dir
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in "${dirs[@]}"; do
    if [[ -f "$dir/lib${lib}.a" ]]; then
      echo "$dir/lib${lib}.a"
      return 0
    fi
  done
  return 1
}

# **The package** — the library, the header, the version, what is inside, and
# the TLS libraries the product has to link after it.
write_package() {
  local header="$1"
  if [[ -n "$header" && -f "$header" ]]; then
    cp "$header" "$pkg/duckdb.h"
  fi

  echo "$version" > "$pkg/version.txt"
  if [[ ${#features[@]} -gt 0 ]]; then
    printf '%s\n' "${features[@]}" > "$pkg/features.txt"
  fi

  # **What to link** — one line per library: the name, and `:static` when the
  # archive that travels with the package is the one to use.
  #
  # **Each one once** — the resolver adds a name again when it finds it a
  # second time, and a line that is there twice is a library linked twice:
  # rustc refuses to change the modifiers of a library it already has
  # ("overriding linking modifiers from command line is not supported"), so
  # the package does not link at all.
  if [[ ${#link_lines[@]} -gt 0 ]]; then
    printf '%s\n' "${link_lines[@]}" | awk '!seen[$0]++' > "$pkg/link.txt"
  fi
  # **Where to look** — the directories the product's link has to be told
  # about: the one the archives that travel with the package are in (that
  # one is inside the package, so it is a relative path), and the platform's.
  {
    echo "deps"
    if [[ ${#link_search[@]} -gt 0 ]]; then
      printf '%s\n' "${link_search[@]}"
    fi
  } > "$pkg/link-search.txt"

  mkdir -p "$out"
  package="$out/duckdb-$version-$target$package_suffix.tar.xz"
  tar cJf "$package" -C "$pkg" .
  echo "packaged $package:"
  ls -la "$pkg" | sed 's/^/  /'

  # **The checklist** — a package that does not pass it is not published, and
  # a product does not have to test it again.
  echo "checking the package"
  check_package "$pkg"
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
  local build="$work/cmake"

  echo "fetching the DuckDB $version source"
  # **HTTP/1.1** — some networks break the framing of the second version.
  curl -fsSL --http1.1 --retry 3 --retry-all-errors --connect-timeout 30 --max-time 900 \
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
  cmake -S "$src" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DDUCKDB_EXPLICIT_VERSION="$version" \
    -DBUILD_UNITTESTS=OFF \
    -DBUILD_SHELL=OFF \
    -DBUILD_BENCHMARKS=OFF \
    -DENABLE_SANITIZER=OFF \
    -DEXTENSION_STATIC_BUILD=1 \
    -DSKIP_EXTENSIONS="icu" \
    -DOPENSSL_USE_STATIC_LIBS="$openssl_static" \
    -DCURL_USE_STATIC_LIBS="$curl_static" \
    -DOPENSSL_ROOT_DIR="$OPENSSL_ROOT" \
    -DCURL_ROOT_DIR="$CURL_ROOT"

  # **What is compiled in** — the loader says, and the build writes it when it
  # is configured. Every one of them is a target of its own: the extensions
  # and the capabilities are archives, not part of the library.
  local loader="$build/src/duckdb_static_extension_loader.c"
  local names
  names="$(sed -n 's|^// Registers the extensions: ||p' "$loader" | head -1)"
  if [[ -z "$names" ]]; then
    echo "the build did not write the loader ($loader)" >&2
    exit 1
  fi
  echo "the extensions that are compiled in: $names"
  compiled_in="$names"

  local targets="duckdb_static"
  local name target
  for name in $names; do
    target="$(cmake_target_for "$build" "$name" || true)"
    if [[ -z "$target" ]]; then
      echo "the build does not know a target for $name" >&2
      exit 1
    fi
    targets="$targets $target"
  done

  echo "building — this is the slow part"
  cmake --build "$build" -j"$(jobs_count)" --target $targets
}

# **The target that makes that archive** — the build made a directory for
# every target it knows, and that is what says which one it is: an extension
# is `<name>_extension`, a capability is `duckdb_<name>`.
cmake_target_for() {
  local build="$1"
  local name="$2"
  local found
  found="$(find "$build" -type d -name "${name}_extension.dir" -print -quit 2>/dev/null)"
  if [[ -n "$found" ]]; then
    echo "${name}_extension"
    return 0
  fi
  found="$(find "$build" -type d -name "duckdb_${name}.dir" -print -quit 2>/dev/null)"
  if [[ -n "$found" ]]; then
    echo "duckdb_${name}"
    return 0
  fi
  return 1
}

# **The loader** — DuckDB registers the extensions that are compiled in
# through a generated file: it calls the describe function of each one, and
# the describe function is what pulls the extension out of its archive. The
# cmake build writes that file for the programs it links, but not for the
# library, so it is compiled here.
#
# **It is compiled into the program, not into an archive** — the linker drops
# a member of an archive that nothing asks for ⇒ ⇒ ⇒ so the archive is
# merged into the library and the whole of it is linked.
build_loader() {
  local src="$1"
  local build="$2"
  local out_file="$3"
  local loader_src="$build/src/duckdb_static_extension_loader.c"
  local autoregister_src="$src/extension/loader/static_extension_autoregister.cpp"

  if [[ ! -f "$loader_src" ]]; then
    echo "the cmake build did not write the loader ($loader_src)" >&2
    exit 1
  fi

  local obj_dir="$work/loader"
  rm -rf "$obj_dir"
  mkdir -p "$obj_dir"

  if [[ "$target" == *windows* ]]; then
    # **The registration's initializer runs after the library's globals** —
    # MSVC puts the C++ dynamic initializers in `.CRT$XCU`, and the linker
    # concatenates that section in the order the objects appear on the
    # command line ⇒ ⇒ ⇒ so the registration (which writes into DuckDB's
    # global registry) has to come after the library's ⇒ ⇒ ⇒ ⇒
    # `#pragma init_seg` puts its initializer in a **later** section
    # (`.CRT$XCW`) ⇒ ⇒ ⇒ and the linker sorts those sections by name ⇒ ⇒ ⇒
    # so it runs after every `.CRT$XCU` ⇒ ⇒ ⇒ whatever order the archives
    # are in ⇒ ⇒ ⇒.
    #
    # **Forced include** — the pragma has to come before any global object
    # in that file, and `/FI` puts it at the very top.
    local init_seg="$work/init_seg.h"
    printf '#pragma warning(disable: 4075)\n#pragma init_seg(".CRT$XCW")\n' > "$init_seg"
    (
      cd "$obj_dir"
      # **The dash form** — Git Bash turns an argument that starts with a
      # slash into a Windows path.
      MSYS2_ARG_CONV_EXCL='*' cl.exe /nologo /c /EHsc /DDUCKDB_STATIC_BUILD \
        "/FI$(win_path "$init_seg")" \
        "/I$(win_path "$src/src/include")" \
        "$(win_path "$loader_src")" "$(win_path "$autoregister_src")"
    )
    local obj
    local objects=()
    for obj in "$obj_dir"/*.obj; do
      [[ -f "$obj" ]] || continue
      objects+=("$obj")
    done
    if [[ ${#objects[@]} -eq 0 ]]; then
      echo "the loader did not compile" >&2
      exit 1
    fi
    local arg
    local args=()
    for arg in "${objects[@]}"; do
      args+=("$(win_path "$arg")")
    done
    MSYS2_ARG_CONV_EXCL='*' "$MSVC/lib.exe" -NOLOGO "-OUT:$(win_path "$out_file")" "${args[@]}"
    return
  fi

  # **Compiled as C++** — the template is C, but it is compiled with the same
  # compiler as the file that calls it.
  c++ -c -O2 -fPIC -DDUCKDB_STATIC_BUILD -I"$src/src/include" \
    "$loader_src" -o "$obj_dir/loader.o"
  c++ -c -O2 -fPIC -DDUCKDB_STATIC_BUILD \
    "$autoregister_src" -o "$obj_dir/autoregister.o"
  ar -rcs "$out_file" "$obj_dir/loader.o" "$obj_dir/autoregister.o"
}

# **The registration, compiled here (Windows)** — so that its static
# initializer can be put in a later section ⇒ ⇒ ⇒.
#
# DuckDB's own file (`extension/loader/static_extension_autoregister.cpp`) has
# a global object whose constructor calls `duckdb_register_static_extensions()`
# ⇒ ⇒ ⇒ and that writes into DuckDB's global registry ⇒ ⇒ ⇒ ⇒ the
# initializer has to run **after** the library's globals ⇒ ⇒ ⇒.
#
# MSVC puts the C++ dynamic initializers in `.CRT$XCU` and the linker
# concatenates that section in the order the objects appear on the command
# line ⇒ ⇒ ⇒ ⇒ `#pragma init_seg` puts this one in `.CRT$XCW` ⇒ ⇒ ⇒ and the
# linker sorts those sections by name ⇒ ⇒ ⇒ so it runs after every
# `.CRT$XCU` ⇒ ⇒ ⇒ whatever order the archives are in ⇒ ⇒ ⇒.
#
# **It is compiled here, not taken from the crate's build** — the crate
# compiles it too, but without the pragma ⇒ ⇒ ⇒ and the pragma has to come
# before any global object in that file ⇒ ⇒ ⇒.
build_registration_windows() {
  local out_file="$1"
  local sources=""
  sources="$(find_newest "$repo/target/duckdb-sources" -name "static_extension_autoregister_rs.cpp")"
  if [[ -z "$sources" ]]; then
    sources="$(find_newest "$repo/target/$target/duckdb-sources" -name "static_extension_autoregister_rs.cpp")"
  fi
  if [[ -z "$sources" ]]; then
    echo "the DuckDB sources are not there — the registration cannot be compiled" >&2
    exit 1
  fi
  local root
  root="$(dirname "$sources")"

  local init_seg="$work/init_seg.h"
  printf '#pragma warning(disable: 4075)\n#pragma init_seg(".CRT$XCW")\n' > "$init_seg"

  local obj_dir="$work/registration"
  rm -rf "$obj_dir"
  mkdir -p "$obj_dir"
  (
    cd "$obj_dir"
    # **The dash form** — Git Bash turns an argument that starts with a
    # slash into a Windows path.
    MSYS2_ARG_CONV_EXCL='*' cl.exe /nologo /c /MD /EHsc /W0 /DDUCKDB_STATIC_BUILD \
      "/FI$(win_path "$init_seg")" \
      "/I$(win_path "$root/duckdb/extension/loader")" \
      "$(win_path "$sources")"
  )
  local obj
  local objects=()
  for obj in "$obj_dir"/*.obj; do
    [[ -f "$obj" ]] || continue
    objects+=("$(win_path "$obj")")
  done
  if [[ ${#objects[@]} -eq 0 ]]; then
    echo "the registration did not compile" >&2
    exit 1
  fi
  MSYS2_ARG_CONV_EXCL='*' "$MSVC/lib.exe" -NOLOGO "-OUT:$(win_path "$out_file")" "${objects[@]}"
}

# **The archive of that name** — the extension's own, or the capability's.
# Each one is an archive of its own: the extension is not in the library, and
# the loader is what pulls it in.
cmake_archive_for() {
  local build="$1"
  local name="$2"
  local archive
  archive="$(find_newest "$build" -name "lib${name}_extension.a")"
  if [[ -z "$archive" ]]; then
    archive="$(find_newest "$build" -name "libduckdb_${name}.a")"
  fi
  if [[ -z "$archive" ]]; then
    echo "the archive of $name is not in the build" >&2
    return 1
  fi
  echo "$archive"
}

# **Where to look** — the same directory twice is noise on the link line.
add_search_dir() {
  local dir="$1"
  local known
  if [[ ${#link_search[@]} -gt 0 ]]; then
    for known in "${link_search[@]}"; do
      [[ "$known" == "$dir" ]] && return 0
    done
  fi
  link_search+=("$dir")
}

# **Which libraries travel with the package** — the default, per platform.
#
# **On macOS** the whole closure travels: the shared ones are Homebrew's,
# and a customer does not have Homebrew. The binary stays one file.
#
# **On Linux** the closure is the platform's: every distribution has
# libnghttp2, libidn2, libpsl, libbrotli, libzstd, zlib and libgssapi_krb5,
# and carrying them makes the package much bigger for nothing.
resolve_static_libs() {
  if [[ -n "$static_libs" ]]; then
    if [[ "$static_libs" == "all" ]]; then
      static_all=1
      static_libs=""
      echo "the libraries that travel: all of them (the environment says so)"
    else
      echo "the libraries that travel: $static_libs (the environment says so)"
    fi
    return
  fi
  case "$target" in
    *apple*) static_all=1 ;;
    *) static_libs="ssl crypto curl" ;;
  esac
  if [[ "$static_all" == "1" ]]; then
    echo "the libraries that travel: all of them"
  else
    echo "the libraries that travel: $static_libs"
  fi
}

# **The TLS libraries** — httpfs reads https through OpenSSL and libcurl, so
# the product needs them. They are not part of the DuckDB archive: they are
# linked after it, and the ones the platform has as archives travel with the
# package.
collect_deps() {
  local flags=""
  # **The list comes from the same place the build got them** — the curl that
  # is being linked, not one that happens to be on the path.
  if [[ -x "$CURL_ROOT/bin/curl-config" ]]; then
    flags="$("$CURL_ROOT/bin/curl-config" --static-libs 2>/dev/null || true)"
  fi
  if [[ -z "$flags" ]]; then
    flags="$(pkg-config --static --libs libcurl 2>/dev/null || true)"
  fi
  if [[ -z "$flags" ]]; then
    flags="-lcurl -lssl -lcrypto"
  fi

  deps="$pkg/deps"
  rm -rf "$deps"
  mkdir -p "$deps"

  local lib archive dir seen=""
  # **The names** — the flags say them as `-lfoo` or as the path of the
  # archive itself.
  local names
  names="$(echo "$flags" | tr ' ' '\n' | awk '
    /^-l/ { print substr($0, 3); next }
    /\/lib.*\.(a|so|dylib)$/ {
      name = $0
      sub(/^.*\/lib/, "", name)
      sub(/\.(a|so|dylib)$/, "", name)
      print name
    }')"
  # **Where they are** — the flags say, and that is where the build got
  # them too: the same directories, the same version.
  local search
  search="$(echo "$flags" | tr ' ' '\n' | sed -n 's|^-L||p')"
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in $search; do
    if [[ -d "$dir" ]]; then
      link_search+=("$dir")
      # **And they are where the libraries are** — Homebrew's are keg-only,
      # so they are not in the prefix, and the ones the TLS libraries were
      # built with are the ones that have to be used.
      extra_dirs+=("$dir")
    fi
  done
  for lib in $names; do    # **The C++ runtime** — it is not ours: the product links it itself.
    case "$lib" in
      stdc++ | c++ | gcc_s | m) continue ;;
    esac
    # **Once** — the list says the same library more than once.
    case "$seen" in
      *" $lib "*) continue ;;
    esac
    seen="$seen $lib "

    archive=""
    if [[ "$static_all" == "1" ]]; then
      archive="$(static_archive_path "$lib" || true)"
    else
      case " $static_libs " in
        *" $lib "*) archive="$(static_archive_path "$lib" || true)" ;;
      esac
    fi
    if [[ -n "$archive" ]]; then
      cp "$archive" "$deps/"
      # **Writable** — the archive of a package is often read-only, and the
      # next one may be the same file.
      chmod u+w "$deps/lib${lib}.a"
      link_lines+=("${lib}:static")
      echo "  $lib — the archive travels with the package"
    else
      # **The platform's own** — the shared one. The static one is the
      # closure this route is trying not to carry, and the trial link
      # below says whether anything wants it at all.
      found=""
      # **Its own** — a loop variable is the caller's variable until the
      # function returns, and the caller may be using the name.
      local dir
      for dir in $(library_dirs); do
        if [[ -f "$dir/lib${lib}.so" || -f "$dir/lib${lib}.dylib" ]]; then
          add_search_dir "$dir"
          found="$lib"
          break
        fi
      done
      if [[ -n "$found" ]]; then
        link_lines+=("$lib")
        echo "  $lib — the platform's own"
      else
        # **It goes on the link line anyway** — the platform's own linker
        # knows more than this script does: on macOS the SDK has libraries
        # that are not on the disk (libiconv, libresolv), and the linker
        # finds them. If it does not have it either, the trial link says
        # so and the line is taken off again.
        link_lines+=("$lib")
        echo "  $lib — not here; the platform's linker may have it"
      fi
    fi
  done

  # **The frameworks** — on macOS the extension reads the system's
  # certificates, and the static libcurl reads the system's proxy settings.
  # Neither asks for them by name: they are what the archives need.
  if [[ "$target" == *apple* ]]; then
    link_lines+=("framework:CoreFoundation" "framework:Security" "framework:SystemConfiguration")
    echo "  the frameworks: CoreFoundation, Security, SystemConfiguration"
  fi
}

# **One more archive** — the one that has what the linker wants.
add_dep() {
  local archive="$1"
  local name
  name="$(basename "$archive" .a | sed 's/^lib//')"
  cp "$archive" "$deps/"
  chmod u+w "$deps/$(basename "$archive")"
  # **Not again** — a name that is on the line is on it.
  case " ${link_lines[*]} " in
    *" ${name}:static "*) ;;
    *) link_lines+=("${name}:static") ;;
  esac
  echo "  $name — the linker wanted it"
}

# **The trial link** — the library, the loader, and what the package says.
#
# **The whole archives** — the registration is inside, and nothing
# references it.
trial_link() {
  local source="${1:-$work/probe.c}"
  local program="${2:-$work/probe}"
  local flags=() search=() line dir
  local lines=() whole=()
  [[ ${#link_lines[@]} -gt 0 ]] && lines+=("${link_lines[@]}")
  for line in "${lines[@]}"; do
    case "$line" in
      # **The frameworks** — what the archives need on macOS.
      framework:*) flags+=("-framework" "${line#framework:}") ;;
      *:static) flags+=("-l${line%:static}") ;;
      # **The whole ones** — the registration of the statically linked
      # extensions: nothing references it, so the linker has to be told.
      *:whole) whole+=("$(archive_name "${line%:whole}")") ;;
      *) flags+=("-l$line") ;;
    esac
  done
  # **A few passes** — the linker pulls a member out of an archive only
  # when something asks for it, and the archives ask each other (curl asks
  # the Kerberos one, that one asks nettle, nettle asks gmp) ⇒ ⇒ ⇒ so one
  # pass is not enough ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ the members are pulled once either way
  # ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ so the passes cost nothing but the line length ⇒ ⇒ ⇒.
  local pass
  local base=("${flags[@]}")
  for pass in 1 2 3 4 5 6 7 8; do
    flags+=("${base[@]}")
  done
  local dirs=("$pkg" "$pkg/deps")
  [[ ${#link_search[@]} -gt 0 ]] && dirs+=("${link_search[@]}")
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in "${dirs[@]}" $(library_dirs); do
    # **Only the ones that are there** — the linker warns about the others.
    [[ -d "$dir" ]] || continue
    search+=("-L$dir")
  done
  # **The archives that go in whole** — the linker is told about them by
  # their path, because nothing references them.
  local load=()
  for name in "${whole[@]}"; do
    if [[ "$target" == *apple* ]]; then
      load+=("-Wl,-force_load,$pkg/$name")
    else
      load+=(-Wl,--whole-archive "$pkg/$name" -Wl,--no-whole-archive)
    fi
  done
  # **The C++ runtime** — the DuckDB in there is C++.
  if [[ "$target" == *apple* ]]; then
    cc "$source" -I"$pkg" -o "$program" \
      "${link_extra[@]+"${link_extra[@]}"}" \
      "${search[@]}" \
      "${load[@]}" \
      "${flags[@]}" -lc++ 2> "$work/link.log"
  else
    cc "$source" -I"$pkg" -o "$program" \
      "${link_extra[@]+"${link_extra[@]}"}" \
      "${search[@]}" \
      "${load[@]}" \
      "${flags[@]}" -lstdc++ -lm -lpthread -ldl 2> "$work/link.log"
  fi
}

# **The file name of an archive in the package** — the link line says the
# name, the file has the platform's shape.
archive_name() {
  local name="$1"
  if [[ "$target" == *windows* ]]; then
    echo "$name.lib"
  else
    echo "lib$name.a"
  fi
}

# **What the package says it needs** — the link line and where to look. A
# package that is published has to be able to say this by itself: the
# product reads the same two files.
read_link_txt() {
  local dir="$1"
  link_lines=()
  link_search=()
  local line
  if [[ -f "$dir/link.txt" ]]; then
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      link_lines+=("$line")
    done < "$dir/link.txt"
  fi
  if [[ -f "$dir/link-search.txt" ]]; then
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      if [[ "$line" == /* ]]; then
        link_search+=("$line")
      else
        link_search+=("$dir/$line")
      fi
    done < "$dir/link-search.txt"
  fi
}

# **The same trial link, with MSVC** — the libraries are named with their
# extension, and the whole archive is `/WHOLEARCHIVE:`.
link_trial_msvc() {
  local source="$1" program="$2"
  local libs=() dirs=() line
  for line in "${link_lines[@]}"; do
    case "$line" in
      *:whole) libs+=("/WHOLEARCHIVE:${line%:whole}.lib") ;;
      *:static) libs+=("${line%:static}.lib") ;;
      framework:*) ;;
      *) libs+=("${line}.lib") ;;
    esac
  done
  dirs+=("$pkg" "$pkg/deps")
  if [[ ${#link_search[@]} -gt 0 ]]; then
    dirs+=("${link_search[@]}")
  fi
  local path_args=()
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in "${dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    path_args+=("/LIBPATH:$(win_path "$dir")")
  done
  # **/MD** — the dynamic C runtime, which is what the archive was built
  # against (the C++ compiler picks it by default; a program that links it
  # by hand has to say so).
  #
  # **/DDUCKDB_STATIC_BUILD** — the header declares every C API function as
  # `__declspec(dllimport)` unless this is defined ⇒ ⇒ ⇒ the linker writes an
  # import table entry for `duckdb.dll` ⇒ ⇒ ⇒ the exe will not start without
  # that DLL on disk (`Win32 error 0n2`) ⇒ ⇒ ⇒ and the shell sees exit 127.
  # The symbols are in `duckdb_static.lib` itself, so the declaration has to
  # be plain.
  #
  # **/OPT:NOREF** — MSVC's linker drops a function nothing references
  # (`/OPT:REF`), and the library was built with `/Gy` (every function in a
  # section of its own) ⇒ ⇒ ⇒ so the catalog is dropped ⇒ ⇒ ⇒ and the
  # transaction manager is left without it ⇒ ⇒ ⇒ and the database says
  # "DuckTransactionManager should only be created together with a
  # DuckCatalog" ⇒ ⇒ ⇒ and, before that, the static initializer crashes.
  # Nothing is dropped that the program does not ask for by name.
  MSYS2_ARG_CONV_EXCL='*' cl.exe /nologo /MD /DDUCKDB_STATIC_BUILD \
    "/I$(win_path "$pkg")" \
    "$(win_path "$source")" "/Fe:$(win_path "$program")" \
    /link /OPT:NOREF "${path_args[@]}" "${libs[@]}" 2> "$work/link.log"
}

# **Who has what the linker wants** — the archives around, once.
find_providers() {
  local missing="$1"
  local archive dir
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in $(library_dirs); do
    for archive in "$dir"/*.a; do
      [[ -f "$archive" ]] || continue
      if [[ -f "$deps/$(basename "$archive")" ]]; then
        continue
      fi
      # **The symbols** — into a variable, not a pipe: `grep -q` leaves the
      # pipe early, and the one that wrote into it is killed by the signal
      # ⇒ ⇒ ⇒ and the pipeline's status is then the signal's ⇒ ⇒ ⇒.
      local symbols
      symbols="$(nm --defined-only "$archive" 2>/dev/null | awk '{print $NF}')"
      if grep -qxF -f "$missing" <<< "$symbols" 2>/dev/null; then
        echo "$archive"
      fi
    done
  done
}

# **The symbols of a shared library** — the names without the version the
# file carries them under (`foo@@GLIBC_2.2.5` is `foo` to the linker).
#
# **Two tools** — the GNU one and the one in Apple's tools.
dynamic_symbols() {
  local lib="$1"
  local out=""
  out="$(nm -D --defined-only "$lib" 2>/dev/null | awk '{print $NF}' | sed 's/@.*//')"
  if [[ -z "$out" ]]; then
    out="$(nm -gU "$lib" 2>/dev/null | awk '{print $NF}' | sed 's/@.*//')"
  fi
  printf '%s\n' "$out"
}

# **Who has what the linker wants, as a shared library** — the platform's
# own. The closure of libcurl (Kerberos, ICU, nghttp2, idn2, psl, brotli,
# zstd, zlib) is the platform's, and this is where it is found.
#
# **Only the ones the linker can ask for** — `libfoo.so`, not
# `libfoo.so.3`: the `-lfoo` the product's link uses needs the first.
find_shared_providers() {
  local missing="$1"
  local dir lib symbols
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in $(library_dirs); do
    for lib in "$dir"/lib*.so "$dir"/lib*.dylib; do
      [[ -f "$lib" ]] || continue
      symbols="$(dynamic_symbols "$lib")"
      [[ -z "$symbols" ]] && continue
      if grep -qxF -f "$missing" <<< "$symbols" 2>/dev/null; then
        echo "$lib"
      fi
    done
  done
}

# **The package has to link on its own** — a machine that has nothing but
# the package ⇒ ⇒ ⇒ so the harvest tries it ⇒ ⇒ ⇒ and what the linker says
# is missing is looked for among the archives around ⇒ ⇒ ⇒.
#
# **An archive is not the whole of a library** — brotli's decoder wants the
# common part, and nothing says so ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ the linker says it ⇒ ⇒ ⇒.
link_trial() {
  local round missing providers archive
  # **The program to link** — the caller may bring its own (the verify
  # mode has one that does more than ask for one).
  local source="${1:-$work/probe.c}"
  local program="${2:-$work/probe}"
  cat > "$work/probe.c" <<'EOF'
#include "duckdb.h"

int main(void) {
	duckdb_database db;
	duckdb_connection con;
	duckdb_result result;
	if (duckdb_open(0, &db)) return 1;
	if (duckdb_connect(db, &con)) return 1;
	if (duckdb_query(con, "SELECT 1", &result)) return 1;
	duckdb_destroy_result(&result);
	duckdb_disconnect(&con);
	duckdb_close(&db);
	return 0;
}
EOF
  for round in 1 2 3 4 5; do
    if trial_link "$source" "$program"; then
      echo "  the package links on its own"
      return 0
    fi
    # **A library the platform does not have** — the linker says so, and
    # then the package must not say it either.
    gone="$(grep -aoE "library '[^']+' not found for -l[^ ]+|cannot find -l[^ ]+" "$work/link.log" \
      | sed -E 's/.*-l//' | sort -u || true)"
    if [[ -n "$gone" ]]; then
      for name in $gone; do
        kept=()
        if [[ ${#link_lines[@]} -gt 0 ]]; then
          for line in "${link_lines[@]}"; do
            [[ "$line" == "$name" || "$line" == "$name:static" ]] && continue
            kept+=("$line")
          done
        fi
        link_lines=("${kept[@]}")
        echo "  $name — the platform does not have it; off the link line"
      done
      continue
    fi
    # **What the linker says is missing** — the two linkers say it in two
    # ways.
    missing="$work/missing.txt"
    { grep -aoE "undefined reference to \`[^']+'|\"(_?[A-Za-z_][A-Za-z0-9_]*)\", referenced from" \
        "$work/link.log" || true; } \
      | sed -E "s/^undefined reference to \`([^']+)'$/\1/; s/^\"(_?[A-Za-z_][A-Za-z0-9_]*)\", referenced from$/\1/" \
      | sort -u > "$missing"
    # **Who wants it** — the linker says which file the reference came from,
    # and that is what says whose closure it is.
    { grep -a "referenced from" "$work/link.log" || true; } \
      | sort -u > "$work/missing-context.txt"
    if [[ -s "$work/missing-context.txt" ]]; then
      echo "  what asks for it:"
      head -5 "$work/missing-context.txt" | sed 's/^/    /'
    fi
    if [[ ! -s "$missing" ]]; then
      echo "the package does not link, and the linker did not say what is missing:" >&2
      tail -40 "$work/link.log" >&2
      return 1
    fi
    # **The platform's own first** — the closure of libcurl (Kerberos,
    # ICU, nghttp2, idn2, psl, brotli, zstd, zlib) is the platform's, and
    # carrying it in the package is what this route is trying not to do.
    shared="$(find_shared_providers "$missing")"
    added=0
    for lib in $shared; do
      name="$(basename "$lib")"
      name="${name#lib}"
      name="${name%.so}"
      name="${name%.dylib}"
      # **Not one that travels** — it is in the package already, and the
      # linker would find the same symbol twice.
      if [[ "$static_all" == "1" ]]; then
        continue
      fi
      case " $static_libs " in
        *" $name "*) continue ;;
      esac
      # **Not again** — a name that is on the line is on it.
      case " ${link_lines[*]} " in
        *" $name "*) ;;
        *) link_lines+=("$name") ;;
      esac
      add_search_dir "$(dirname "$lib")"
      added=$((added + 1))
      echo "  $name — the platform's own"
    done
    if [[ "$added" -gt 0 ]]; then
      continue
    fi
    providers="$(find_providers "$missing")"
    if [[ -z "$providers" ]]; then
      echo "the package does not link, and no archive around has what it wants:" >&2
      head -20 "$missing" >&2
      tail -20 "$work/link.log" >&2
      return 1
    fi
    for archive in $providers; do
      add_dep "$archive"
    done
  done
  echo "the package still does not link after five rounds" >&2
  tail -40 "$work/link.log" >&2
  return 1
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
#
# **Or the one that was asked for** — the Apple targets are cross-built here
# with zig, because the macOS runners are scarce (one waited thirteen hours
# for one).
host="$(rustc -vV | awk '/^host:/{print $2}')"
target="${DUDB_TARGET:-$host}"
cross=0
if [[ "$target" != "$host" ]]; then
  cross=1
fi
echo "the target: $target (the host is $host)"

# **The platform's names.** The `cc` crate writes `libduckdb.a` on unix and
# `duckdb.lib` on MSVC, and the linker looks for `libduckdb_static.a` and
# `duckdb_static.lib` respectively.
if [[ "$target" == *windows* ]]; then
  library_name="duckdb.lib"
  registration_name="duckdb_static_extension_autoregister.lib"
  final_name="duckdb_static.lib"
  loader_name="duckdb_static_extension_loader.lib"
else
  library_name="libduckdb.a"
  registration_name="libduckdb_static_extension_autoregister.a"
  final_name="libduckdb_static.a"
  loader_name="libduckdb_static_extension_loader.a"
fi

# **The real tools on Windows.** Git Bash has a `link` of its own — a
# coreutils program — and it is on the PATH first, so the build would call
# that one instead of the Microsoft's. Visual Studio knows where its tools
# are, and it says so.
if [[ "$target" == *windows* ]]; then
  # **The tools for the architecture being built** — Visual Studio keeps a
  # directory per target, and the machine's own architecture is not always
  # the one being built (the `windows-11-arm` runner builds the ARM64
  # library) ⇒ ⇒ ⇒ the x64 tools would build x64 code under an ARM64 name
  # ⇒ ⇒ ⇒ and the product's link would say "library machine type 'x64'
  # conflicts with target machine type 'ARM64'" ⇒ ⇒ ⇒.
  case "$target" in
    aarch64-pc-windows-msvc) msvc_arch="arm64" ;;
    *) msvc_arch="x64" ;;
  esac
  vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
  if [[ -x "$vswhere" ]]; then
    MSVC="$("$vswhere" -latest -products '*' -find "VC/Tools/MSVC/*/bin/Host*/$msvc_arch" 2>/dev/null | head -1)"
  fi
  if [[ -z "$MSVC" ]]; then
    # **Its own** — a loop variable is the caller's variable until the
    # function returns, and the caller may be using the name.
    local dir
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

# **Where pkg-config looks** — Homebrew's keg-only libraries are not on the
# path, and on macOS they are the ones there are.
pkg_extra=""
prefix=""
if command -v brew >/dev/null 2>&1; then
  for formula in openssl openssl@3 curl; do
    prefix="$(brew --prefix "$formula" 2>/dev/null || true)"
    if [[ -n "$prefix" && -d "$prefix/lib/pkgconfig" ]]; then
      pkg_extra="$pkg_extra:$prefix/lib/pkgconfig"
    fi
  done
fi
if [[ -n "$pkg_extra" ]]; then
  export PKG_CONFIG_PATH="${pkg_extra#:}:${PKG_CONFIG_PATH:-}"
fi

# **Where the TLS libraries are** — pkg-config says, and the platform's own
# when it says nothing.
OPENSSL_ROOT="$(pkg-config --variable=prefix openssl 2>/dev/null || true)"
OPENSSL_ROOT="${OPENSSL_ROOT:-/usr}"
CURL_ROOT="$(pkg-config --variable=prefix libcurl 2>/dev/null || true)"
CURL_ROOT="${CURL_ROOT:-/usr}"
echo "the TLS libraries: OpenSSL in $OPENSSL_ROOT, libcurl in $CURL_ROOT"

# **Static or not** — the product is one file to deploy ⇒ ⇒ ⇒ so the TLS
# libraries have to be the static ones ⇒ ⇒ ⇒ when the platform has them.
openssl_static=OFF
curl_static=OFF
if [[ -f "$OPENSSL_ROOT/lib/libssl.a" ]]; then openssl_static=ON; fi
if [[ -f "$CURL_ROOT/lib/libcurl.a" ]]; then curl_static=ON; fi
echo "the TLS libraries: OpenSSL static=$openssl_static, libcurl static=$curl_static"

# **Which libraries travel with the package** — it depends on the platform.
resolve_static_libs

# **Where pkg-config looks** — the TLS libraries' own directories come first:
# the platform's own are for the platform.
pkg_dirs="$OPENSSL_ROOT/lib/pkgconfig:$CURL_ROOT/lib/pkgconfig"
if [[ -n "${PKG_CONFIG_PATH:-}" ]]; then
  pkg_dirs="$pkg_dirs:$PKG_CONFIG_PATH"
fi
export PKG_CONFIG_PATH="$pkg_dirs"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pkg="$work/pkg"
mkdir -p "$pkg"

echo "compiling DuckDB $version for $target — this is the slow part"

# **The C probe** — the program that links the package on its own: it writes
# a Parquet file, reads it back, and downloads the extension that is not
# inside it.
write_c_probe() {
  cat > "$work/verify.c" <<'EOF'
#include "duckdb.h"
#include <stdio.h>

int main(int argc, char **argv) {
    duckdb_database db;
    duckdb_connection con;
    duckdb_result result;
    char statement[1024];
    const char *path = argc > 1 ? argv[1] : "verify.parquet";

    if (duckdb_open(0, &db)) { fprintf(stderr, "open failed\n"); return 1; }
    if (duckdb_connect(db, &con)) { fprintf(stderr, "connect failed\n"); return 2; }

    /* **The Parquet extension is inside** — write a file, read it back. */
    snprintf(statement, sizeof statement,
             "COPY (SELECT 42 AS answer) TO '%s' (FORMAT PARQUET)", path);
    if (duckdb_query(con, statement, &result)) {
        fprintf(stderr, "the parquet write failed: %s\n", duckdb_result_error(&result));
        return 3;
    }
    duckdb_destroy_result(&result);

    snprintf(statement, sizeof statement,
             "SELECT answer FROM read_parquet('%s')", path);
    if (duckdb_query(con, statement, &result)) {
        fprintf(stderr, "the parquet read failed: %s\n", duckdb_result_error(&result));
        return 4;
    }
    if (duckdb_value_int64(&result, 0, 0) != 42) {
        fprintf(stderr, "the answer is not 42\n");
        return 5;
    }
    duckdb_destroy_result(&result);

    /* **The extension that is not inside** — it is downloaded when it is
       needed, and that is the path a box without a network does not take. */
    if (duckdb_query(con, "INSTALL httpfs", &result)) {
        fprintf(stderr, "the httpfs install failed: %s\n", duckdb_result_error(&result));
        return 6;
    }
    duckdb_destroy_result(&result);
    if (duckdb_query(con, "LOAD httpfs", &result)) {
        fprintf(stderr, "the httpfs load failed: %s\n", duckdb_result_error(&result));
        return 7;
    }
    duckdb_destroy_result(&result);

    printf("the package works\n");
    duckdb_disconnect(&con);
    duckdb_close(&db);
    return 0;
}
EOF
}

# **The checklist** — what a package has to pass before it is published, and
# before a product may trust it.
#
# The steps, and what each one proves:
#
#   1. **the package is whole** — every file a product needs is there
#   2. **the C probe links** — the package says what it needs, and that is enough
#   3. **the C probe runs** — it writes a Parquet file and reads it back
#   4. **the Rust probe links** — the product's side: rustc's link is not the C one
#   5. **the Rust probe runs** — with nothing to download, so what works is inside
#
# **Steps 3 to 5 need the machine of the target** — a package built for another
# platform can be looked at here, not run here.
check_package() {
  # **Its own name** — a function called below loops over directories under
  # the name `dir`, and a loop variable is the caller's variable until the
  # function returns.
  local package_dir="$1"
  local failed=0
  local notes=()

  # **The machine** — what this machine can build and run: the target's own
  # triple, or the other architecture of the same platform on a Mac (Rosetta
  # runs it), or nothing.
  local machine="none"
  local arch_flags=() runner=""
  if [[ "$target" == "$host" ]]; then
    machine="machine"
  elif [[ "${target#*-}" == "${host#*-}" && "$target" == *apple-darwin ]]; then
    machine="rosetta"
    case "$target" in
      x86_64-apple-darwin) arch_flags=(-arch x86_64); runner="arch -x86_64" ;;
      aarch64-apple-darwin) arch_flags=(-arch arm64) ;;
    esac
  fi

  pass() { printf '  ok   %s\n' "$1"; notes+=("ok   $1"); }
  fail() { printf '  FAIL %s\n' "$1" >&2; notes+=("FAIL $1"); failed=$((failed + 1)); }
  skip() { printf '  --   %s\n' "$1"; notes+=("--   $1"); }

  echo "=== the checklist"

  # **1. the package is whole**
  local missing=() file
  for file in version.txt features.txt link.txt link-search.txt duckdb.h; do
    [[ -f "$package_dir/$file" ]] || missing+=("$file")
  done
  local library="$package_dir/$(archive_name duckdb_static)"
  [[ -f "$library" ]] || missing+=("$(basename "$library")")
  if [[ ${#missing[@]} -eq 0 ]]; then
    pass "the package has every file a product needs"
  else
    fail "the package is missing: ${missing[*]}"
  fi

  # **What is in it** — the analysis, not only the verdict.
  echo "--- what is in it"
  if [[ -f "$package_dir/version.txt" ]]; then
    echo "  the DuckDB version: $(tr -d '\r\n' < "$package_dir/version.txt")"
  fi
  if [[ -f "$package_dir/features.txt" ]]; then
    echo "  the extensions it says: $(tr '\n' ' ' < "$package_dir/features.txt")"
  fi
  if [[ -f "$library" ]]; then
    echo "  the library: $(du -h "$library" | cut -f1)  ($(basename "$library"))"
  fi
  if [[ -d "$package_dir/deps" ]]; then
    echo "  the libraries that travel with it: $(ls "$package_dir/deps" | wc -l | tr -d ' ')"
  fi
  if [[ -f "$package_dir/link.txt" ]]; then
    sed 's/^/  what it says to link: /' "$package_dir/link.txt"
  fi

  # **What the package says it needs.**
  read_link_txt "$package_dir"

  if [[ "$machine" == "none" ]]; then
    # **A package for another platform** — it can be looked at here, not
    # linked or run. The same command on a machine of that platform does
    # the rest.
    skip "the C probe links and runs — this machine is $host and the target is $target"
    skip "the Rust probe links and runs — this machine is $host and the target is $target"
    echo "  ⇒ run this command on a machine of $target for the rest of the checklist"
    echo "=== the summary"
    for line in "${notes[@]}"; do echo "  $line"; done
    if [[ $failed -gt 0 ]]; then
      echo "  $failed step(s) failed" >&2
      return 1
    fi
    echo "  what could be checked here passed"
    return 0
  fi

  # **2. the C probe links**
  write_c_probe
  echo "--- the C probe"
  # **The architecture** — the other one of this platform, when the machine
  # has both (Rosetta runs the x86_64 one on an ARM64 Mac).
  link_extra=("${arch_flags[@]+"${arch_flags[@]}"}")
  if [[ "$target" == *windows* ]]; then
    if link_trial_msvc "$work/verify.c" "$work/verify.exe"; then
      pass "the C probe links on its own"
    else
      fail "the C probe does not link"
    fi
  else
    if link_trial "$work/verify.c" "$work/verify"; then
      pass "the C probe links on its own"
    else
      fail "the C probe does not link"
    fi
  fi

  # **3. the C probe runs**
  local program="verify"
  if [[ "$target" == *windows* ]]; then
    program="verify.exe"
  fi
  if ( cd "$work" && $runner "$work/$program" "verify.parquet" > "$work/verify.log" 2>&1 ); then
    pass "the C probe writes a Parquet file and reads it back"
  else
    fail "the C probe does not run"
    sed 's/^/    /' "$work/verify.log" | tail -20 >&2
  fi

  # **4 and 5. the Rust probe** — the product's side. A C program is not it:
  # rustc puts a static library inside its own archive unless it is told not
  # to, so the link is not the same one. And the probe takes the network
  # away first, so that a Parquet file that appears says the extension is in
  # the library and not that it was fetched.
  echo "--- the Rust probe"
  # **The path as it is** — Git Bash turns a POSIX path into a Windows one
  # for the native program it starts, and a path it has already turned does
  # not survive that.
  local probe_dir="$package_dir"
  echo "    the package directory: $probe_dir"
  ls "$probe_dir" | sed 's/^/      /'
  # **The target's own triple** — the program has to be built for the
  # package's architecture, not the machine's.
  local probe_target=()
  if [[ "$machine" == "rosetta" ]]; then
    probe_target=(--target "$target")
  fi
  if DUCKDB_LIB_DIR="$probe_dir" DUCKDB_STATIC=1 \
      cargo run --quiet --manifest-path "$repo/scripts/package-probe/Cargo.toml" \
        "${probe_target[@]+"${probe_target[@]}"}" --target-dir "$work/probe-target" > "$work/probe.log" 2>&1; then
    pass "a Rust program links the package the way a product does, and runs"
    sed 's/^/    /' "$work/probe.log" | tail -4
  else
    fail "the Rust probe does not work"
    sed 's/^/    /' "$work/probe.log" | tail -20 >&2
  fi

  echo "=== the summary"
  for line in "${notes[@]}"; do echo "  $line"; done
  if [[ $failed -gt 0 ]]; then
    echo "  $failed step(s) failed" >&2
    return 1
  fi
  echo "  everything passed"
  return 0
}

# **A package, checked** — from the tarball. The target is in the file name,
# unless the caller knows it: the published one is downloaded under a name of
# its own.
#
#   scripts/harvest-duckdb.sh out check <tarball>
check_tarball() {
  local tarball="$1"
  local want="${2:-}"
  if [[ ! -f "$tarball" ]]; then
    echo "there is no package at $tarball" >&2
    exit 1
  fi
  if [[ -n "$want" ]]; then
    # **The httpfs variant** — the name carries a suffix the target does not.
    target="${want%-httpfs}"
  else
    # **The target** — the file name says it: duckdb-<version>-<target>.tar.xz
    local name
    name="$(basename "$tarball")"
    target="$(echo "$name" | sed -E 's/^duckdb-[0-9]+\.[0-9]+\.[0-9]+-//; s/-?httpfs\.tar\.xz$//; s/\.tar\.xz$//')"
  fi
  cross=0
  if [[ "$target" != "$host" ]]; then
    cross=1
  fi
  echo "the target: $target (the host is $host)"

  rm -rf "$pkg"
  mkdir -p "$pkg"
  tar xJf "$tarball" -C "$pkg"
  echo "the package is here:"
  ls -la "$pkg" | sed 's/^/  /'

  check_package "$pkg"
}

# **The published package, checked on this machine** — the one that was
# published, taken from the release: it links on its own, it runs, the
# Parquet extension is inside it, and the extension that is not inside it
# can be downloaded.
#
#   scripts/harvest-duckdb.sh out verify <target>
verify_package() {
  local want="$1"
  local url="https://github.com/sumimi-dev/dudb/releases/download/duckdb-$version/duckdb-$version-$want.tar.xz"
  local file="$work/package.tar.xz"

  echo "taking the package: $url"
  curl -fsSL --http1.1 --retry 3 --retry-all-errors --connect-timeout 30 --max-time 900 \
    -o "$file" "$url"

  check_tarball "$file" "$want"
}

if [[ "$mode" == "verify" ]]; then
  target="${3:-$target}"
  echo "the target: $target (the host is $host)"
  verify_package "$target"
  exit 0
fi

if [[ "$mode" == "check" ]]; then
  check_tarball "${3:?the package to check}"
  exit 0
fi

if [[ "$mode" == "cmake" ]]; then
  # **The name** — this one has httpfs inside, and the amalgamation does not.
  package_suffix="-httpfs"
  build_with_cmake

  # **The pieces** — the library, the extensions that are compiled in, the
  # capabilities DuckDB builds, and the loader that registers them.
  pieces=()
  core="$(find_newest "$work/cmake" -name "$final_name")"
  if [[ -z "$core" ]]; then
    echo "the cmake build did not make the library" >&2
    exit 1
  fi
  pieces+=("$core")

  name=""
  piece=""
  for name in $compiled_in; do
    piece="$(cmake_archive_for "$work/cmake" "$name")" || exit 1
    pieces+=("$piece")
    # **What is inside** — the capabilities are not extensions: they are
    # things DuckDB calls for every database, like the built-in HTTP client.
    if [[ "$piece" == *"_extension.a" ]]; then
      features+=("$name")
    fi
  done

  build_loader "$work/duckdb-src" "$work/cmake" "$pkg/$loader_name"

  # **The ledger** — what each piece is worth. The capabilities are the
  # surprise: the built-in HTTP client is a single header with a great deal
  # of code in it.
  echo "the pieces:"
  piece_name=""
  for piece_name in "${pieces[@]}" "$pkg/$loader_name"; do
    printf '  %10d  %s\n' "$(wc -c < "$piece_name")" "$(basename "$piece_name")"
  done

  merge_into_one "$pkg/$final_name" "${pieces[@]}"

  # **The debug information** — it is not wanted in a release.
  strip_library "$pkg/$final_name"

  # **The format the platform's linker reads.**
  if [[ "$target" == *apple* ]]; then
    to_darwin_archive "$pkg/$final_name"
  fi

  # **How to link** — the loader first (the linker drops what nothing asks
  # for, and nothing asks for the registration), then the library, then what
  # the library needs after it.
  link_lines=("duckdb_static_extension_loader:whole" "duckdb_static:static")

  collect_deps

  # **The header** — the trial link needs it, and the package carries it.
  cp "$work/duckdb-src/src/include/duckdb.h" "$pkg/duckdb.h"

  # **The package has to link on its own** — a machine that has nothing but
  # the package.
  link_trial

  # **The same passes** — the package says what the trial link did.
  deps_lines=()
  for line in "${link_lines[@]}"; do
    case "$line" in
      *:static) deps_lines+=("$line") ;;
    esac
  done
  for pass in 1 2 3 4 5 6 7 8; do
    for line in "${deps_lines[@]}"; do
      link_lines+=("$line")
    done
  done

  write_package "$work/duckdb-src/src/include/duckdb.h"
  exit 0
fi

# **The functions in sections of their own** — DuckDB's amalgamation is one
# .cpp, so the object file is one big `.text` and the linker can only keep
# or drop the whole of it. Every function in a section of its own lets the
# linker drop the ones nothing reaches, which is what macOS's linker does
# anyway (`-dead_strip`, by symbol).
#
# **It is the link that has to be told** — `--gc-sections` — and the product
# is the one that links this library.
#
# **MSVC prunes by default** (`/OPT:REF`) ⇒ ⇒ ⇒ so the library must not be
# built with `/Gy` (every function in a section of its own) ⇒ ⇒ ⇒ or the
# catalog is dropped with it.
#
# **No debug information** — `-g0` says it plainly. zig's clang emits it by
# default, and the archive of the amalgamation then is 1.9 GB (the package
# was 237 MB); without it the archive is the same size as gcc's (168 MB).
#
# **The build machine's paths are not in the archive** — the compiler writes
# the source path into the assert messages, and the path is the build
# machine's home directory. `-ffile-prefix-map` says where the paths go
# instead, and the archive carries the ones we chose.
case "$target" in
  *windows*)
    # **No `/Gy`** — it puts every function in a section of its own, and
    # MSVC's linker prunes by default (`/OPT:REF`) ⇒ ⇒ ⇒ so a function
    # nothing references is dropped ⇒ ⇒ ⇒ and DuckDB's catalog is one of
    # those (nothing asks for it by name; the transaction manager only uses
    # it) ⇒ ⇒ ⇒ and the database says "DuckTransactionManager should only
    # be created together with a DuckCatalog" ⇒ ⇒ ⇒ (and, with the pruning
    # turned off instead, the static initializer crashes).
    #
    # **The library that `duckdb` compiles itself has no `/Gy` either** ⇒ ⇒ ⇒
    # and that one works ⇒ ⇒ ⇒ so the archive has to be built the same way.
    #
    # **/std:c++17** — DuckDB uses `std::string_view`, and MSVC's default
    # is C++14.
    #
    # **MSVC emits no debug information** unless it is asked to, so there is
    # nothing to turn off here.
    #
    # **/bigobj** — the amalgamation's unity build has more sections than
    # the object file format allows: "number of sections exceeded object
    # file format limit".
    export CFLAGS="${CFLAGS:-} /bigobj /std:c++17 /pathmap:$(win_path "$repo")=."
    export CXXFLAGS="${CXXFLAGS:-} /bigobj /std:c++17 /pathmap:$(win_path "$repo")=."
    ;;
  *)
    export CFLAGS="${CFLAGS:-} -ffunction-sections -fdata-sections -g0 -ffile-prefix-map=$repo=."
    export CXXFLAGS="${CXXFLAGS:-} -ffunction-sections -fdata-sections -g0 -ffile-prefix-map=$repo=."
    ;;
esac

# **The build** — the library for the target.
#
# **The cross build** — the Apple targets are compiled here, on a Linux
# machine, with zig: the macOS runners are scarce (one waited thirteen hours
# for one) and zig carries the macOS headers and its own libc++.
#
# **The compilers and the linker** — the `cc` crate passes the target the way
# Apple's clang wants it and zig does not parse that, so the wrappers drop
# it; zig splits a `-Wl,` list on commas, so the linker wrapper rewrites it.
# (The method: `edwinjhlee/ai` → skills/zig-rust-dev.)
setup_cross() {
  local dashed underscored triple
  dashed="$(echo "$target" | tr '[:upper:]' '[:lower:]')"
  underscored="$(echo "$dashed" | tr '-' '_')"
  triple="$(echo "$target" | tr '[:lower:]-' '[:upper:]_')"
  # **The archiver** — LLVM's, not GNU's. The archive of a cross build is
  # in GNU's format, and Apple's linker reads that but not the member that
  # holds the long names ("multiple SYMDEF member files"). LLVM writes the
  # format Apple's linker wants.
  local ar=""
  # **Its own** — a loop variable is the caller's variable until the
  # function returns, and the caller may be using the name.
  local dir
  for dir in "$HOME"/.rustup/toolchains/*/lib/rustlib/*/bin; do
    if [[ -x "$dir/llvm-ar" ]]; then
      ar="$dir/llvm-ar"
      break
    fi
  done
  if [[ -n "$ar" ]]; then
    # **Only the underscored spelling** — bash cannot export a name with a
    # dash in it, and the `cc` crate looks the underscored one up.
    #
    # **And this is what makes the archive readable on a Mac**: LLVM's
    # archiver writes the format the members are in — the members are
    # Mach-O, so the archive is in Apple's format (the long names are
    # `#1/<length>` in the member header, and the symbol table is
    # `__.SYMDEF`). GNU's archiver would write GNU's format, and Apple's
    # linker and rustc both refuse that ("archive member '//' not a
    # mach-o file", "unknown cpu architecture").
    export "AR_${underscored}=$ar"
  else
    echo "  there is no llvm-ar here — the archive will be in GNU's format"
  fi
  export "CC_${underscored}=$repo/scripts/zig-macos-cc.py"
  export "CXX_${underscored}=$repo/scripts/zig-macos-cxx.py"
  export "CC_TARGET=$repo/scripts/zig-macos-cc.py"
  export "CXX_TARGET=$repo/scripts/zig-macos-cxx.py"
  export "CARGO_TARGET_${triple}_LINKER=$repo/scripts/zig-macos-linker.py"
  export "ZIG_LINK_TARGET=$target"
  # **The name with a dash in it** — bash cannot export that, so `env` carries
  # it. (`cc` crate looks those up before `CC_TARGET`.)
  cross_env="CC_${dashed}=$repo/scripts/zig-macos-cc.py CXX_${dashed}=$repo/scripts/zig-macos-cxx.py"
}

build_library() {
  if [[ "$cross" == "1" ]]; then
    setup_cross
    env $cross_env cargo zigbuild --release --lib --target "$target"
  else
    cargo build --release --lib
  fi
}

build_library

# **Where the build put it** — the cross build has its own directory.
build_dir="$repo/target/release"
if [[ "$cross" == "1" ]]; then
  build_dir="$repo/target/$target/release"
fi

# **The library** — the newest one the build made.
lib="$(find_newest "$build_dir/build" -path "*libduckdb-sys*/out/$library_name")"
if [[ -z "$lib" ]]; then
  # **The cache is half a cache** — it can restore the fingerprint of a build
  # without the build itself, and then cargo says everything is ready and
  # nothing is. Building again with a clean slate is the way out.
  echo "the DuckDB library is not there — the build cache is incomplete; building again" >&2
  cargo clean -p libduckdb-sys
  build_library
  lib="$(find_newest "$build_dir/build" -path "*libduckdb-sys*/out/$library_name")"
  if [[ -z "$lib" ]]; then
    echo "the DuckDB library is still not there — the build did not make one" >&2
    exit 1
  fi
fi
outdir="$(dirname "$lib")"

# **The header** — the one the build made. It travels with the package: a
# program that links the library needs it, and the package has to be able
# to say what it needs by itself.
# **Where the crate puts its sources** — next to the profile directory:
# `target/duckdb-sources` for a native build, `target/<triple>/duckdb-sources`
# for a cross build.
header="$(find_newest "$repo/target/duckdb-sources" -name duckdb.h)"
if [[ -z "$header" ]]; then
  header="$(find_newest "$repo/target/$target/duckdb-sources" -name duckdb.h)"
fi
if [[ -n "$header" && -f "$header" ]]; then
  cp "$header" "$pkg/duckdb.h"
  echo "  the header travels with the package"
fi

# **The registration is an archive of its own** — the linker drops what
# nothing asks for, and nothing asks for the registration ⇒ ⇒ ⇒ so it goes
# in whole ⇒ ⇒ ⇒ and it is small ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ the library itself is linked
# the ordinary way ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ what nothing references stays out ⇒ ⇒ ⇒
# (on Linux there is no `dead_strip` ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ so it matters there).
cp "$lib" "$pkg/$final_name"
if [[ "$target" == *windows* ]]; then
  # **Compiled here** — so that its initializer can be put in a later
  # section ⇒ ⇒ ⇒ (see `build_registration_windows`).
  build_registration_windows "$pkg/$registration_name"
else
  cp "$outdir/$registration_name" "$pkg/$registration_name"
fi

# **The debug information** — it is not wanted in a release.
strip_library "$pkg/$final_name"

# **The format the platform's linker reads.**
if [[ "$target" == *apple* ]]; then
  to_darwin_archive "$pkg/$final_name"
  to_darwin_archive "$pkg/$registration_name"
fi

# **How to link** — the registration first (it is the whole archive), then
# the library.
link_lines=("duckdb_static_extension_autoregister:whole" "duckdb_static:static")

# **The Restart Manager** — DuckDB's Windows filesystem code uses it (it
# unlocks the files another process has open), and the `duckdb` crate only
# names it when it compiles the library itself. A product that links this
# package has to name it too.
if [[ "$target" == *windows* ]]; then
  link_lines+=("rstrtmgr")
fi

features=("core_functions" "parquet" "json")
write_package "$header"
