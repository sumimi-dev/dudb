#!/usr/bin/env bash
# **The prebuilt DuckDB** — compile it once, publish it, and let everybody
# else link it.
#
#   scripts/harvest-duckdb.sh <out-dir> [cc]
#
# Compiling DuckDB's amalgamation is 91% to 95% of a product build (measured:
# 11.5 to 20.8 minutes per target in sumimi's release CI, 2m24s on a
# 16-core Mac). This script compiles it **once per target** and packages it,
# so that a product can link it instead of compiling it again.
#
# **The way it is built** — the amalgamation the `duckdb` crate compiles
# (the same crate, the same features: `parquet` and `json` are in there, and
# `core_functions` always is).
#
# **There was a second way** — DuckDB's own build, with `httpfs` inside it.
# It is gone: it cannot be cross-compiled to macOS (cmake needs a macOS
# toolchain, and the archive it made was a Linux one in Apple's format), and
# nobody asked for it. The product fetches the extension it needs at run
# time, which is what it did before.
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
# and `features.txt`, and `link.txt` says what the product has to link after
# the library.

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?the directory the package goes into}"

# **The way** — `cc` is the amalgamation.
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

# **What is inside** — the extensions that are compiled in.
features=()

# **What the product has to link after the library** — the name, and
# `:static` when the archive that travels with the package is the one to use.
link_lines=()

# **Where to look for them** — the directories the product's link has to be
# told about.
link_search=()

# **The flags the link needs on top** — the architecture of the target, when
# it is not the machine's own (a Mac can build for the other architecture of
# its own platform, and Rosetta runs it).
link_extra=()

# **The machine** — its platform and its architecture, the way the link plan
# writes them down.
host_identity() {
  local os arch
  case "$(uname -s)" in
    Darwin) os="macos" ;;
    Linux) os="linux" ;;
    MINGW*|MSYS*|CYGWIN*) os="windows" ;;
    *) os="unknown" ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch="aarch64" ;;
    x86_64|amd64) arch="x86_64" ;;
    *) arch="$(uname -m)" ;;
  esac
  echo "$os-$arch"
}

# **The link plan** — the row for this target on this machine: the linker,
# the flags it needs, and how the Rust probe links.
#
# **Nothing is printed when there is no row.** The machine cannot do that
# link, and the caller says which step it skipped — it does not fall back to
# the machine's own compiler, because a package that links on the wrong
# toolchain is not a package.
link_plan_row() {
  local want_target="$1"
  local file="$repo/scripts/link-plan.tsv"
  local plan_target plan_host plan_c plan_flags plan_probe
  [[ -f "$file" ]] || return 1
  while IFS=$'\t' read -r plan_target plan_host plan_c plan_flags plan_probe; do
    [[ -z "$plan_target" || "$plan_target" == \#* ]] && continue
    if [[ "$plan_target" == "$want_target" && "$plan_host" == "$(host_identity)" ]]; then
      printf '%s\t%s\t%s\n' "$plan_c" "$plan_flags" "$plan_probe"
      return 0
    fi
  done < "$file"
  return 1
}

# **The link plan, on its own** — the linker for a target on this machine,
# and what the Rust probe links with. It is a lookup, not a guess: a target
# this machine cannot link is an error, never the machine's own compiler.
#
#   scripts/harvest-duckdb.sh out toolchain <target>
if [[ "$mode" == "toolchain" ]]; then
  want_target="${3:?the target to look up}"
  plan=""
  if ! plan="$(link_plan_row "$want_target")"; then
    echo "there is no way to link a $want_target package on this machine ($(host_identity))" >&2
    exit 1
  fi
  printf '%s\n' "$plan"
  exit 0
fi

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
  # **LLVM's strip** — the platform's own `strip` reads the objects of the
  # platform it is on, and a Linux machine stripping a macOS archive learns
  # nothing ("file format not recognized") => => => and the package keeps
  # the debug information => => => and the two machines make two different
  # packages => => =>. LLVM's reads both => => => and it is in the Rust
  # toolchain => => =>.
  local tool=""
  local dir
  # **Its own** — a loop variable is the caller's variable until the
  # function returns.
  local dir
  for dir in "${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*/lib/rustlib/*/bin; do
    if [[ -x "$dir/llvm-strip" ]]; then
      tool="$dir/llvm-strip"
      break
    fi
  done
  case "$target" in
    *windows*)
      # **MSVC's own tools do not strip an archive.**
      if [[ -z "$tool" ]]; then
        for dir in "${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*/lib/rustlib/*/bin; do
          if [[ -x "$dir/llvm-strip.exe" ]]; then
            tool="$dir/llvm-strip.exe"
            break
          fi
        done
      fi
      if [[ -z "$tool" ]]; then
        echo "  there is no llvm-strip here — the archive keeps its debug information"
        return 0
      fi
      "$tool" --strip-debug "$archive" || return 0
      ;;
    *apple*)
      if [[ -n "$tool" ]]; then
        "$tool" --strip-debug "$archive" || return 0
      else
        strip -S "$archive" || return 0
      fi
      ;;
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
  for dir in "${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*/lib/rustlib/*/bin; do
    if [[ -x "$dir/llvm-ar" ]]; then
      ar="$dir/llvm-ar"
      break
    fi
  done
  if [[ -z "$ar" ]]; then
    # **A package in GNU's format is a package Apple's linker refuses** — the
    # failure shows up on a Mac, days later, in the customer's hands. So it
    # is an error here, not a note.
    echo "  there is no llvm-ar here — the archive cannot be written in Apple's format" >&2
    return 1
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
  package="$out/duckdb-$version-$target.tar.xz"
  tar cJf "$package" -C "$pkg" .
  echo "packaged $package:"
  ls -la "$pkg" | sed 's/^/  /'

  # **The checklist** — a package that does not pass it is not published, and
  # a product does not have to test it again.
  echo "checking the package"
  check_package "$pkg"
}

# **The loader** — DuckDB registers the extensions that are compiled in
# through a generated file: it calls the describe function of each one, and
# the describe function is what pulls the extension out of its archive.
#
# **It is compiled into the program, not into an archive** — the linker drops
# a member of an archive that nothing asks for ⇒ ⇒ ⇒ so the archive is
# merged into the library and the whole of it is linked.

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

# **Where to look** — the same directory twice is noise on the link line.

# **Which libraries travel with the package** — the default, per platform.
#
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
  # **The linker** — the **target's** toolchain, from the link plan. The
  # machine's own `cc` is not it: on a Linux machine that is gcc, and gcc
  # links neither Mach-O nor `-framework` ⇒ ⇒ ⇒ so the trial link for a
  # macOS package has to go through zig ⇒ ⇒ ⇒ and the plan says so.
  local plan plan_c plan_flags plan_probe
  if ! plan="$(link_plan_row "$target")"; then
    echo "  this machine ($(host_identity)) cannot link a $target package" >&2
    return 1
  fi
  IFS=$'\t' read -r plan_c plan_flags plan_probe <<< "$plan"
  local plan_args=()
  read -r -a plan_args <<< "$plan_flags"
  case "$plan_c" in
    cc)
      cc "$source" -I"$pkg" -o "$program" \
        "${link_extra[@]+"${link_extra[@]}"}" \
        "${search[@]}" \
        "${load[@]}" \
        "${flags[@]}" "${plan_args[@]+"${plan_args[@]}"}" 2> "$work/link.log"
      ;;
    zigcc)
      # **zig** — it carries the macOS headers, `libSystem.tbd` and its own
      # libc++ ⇒ ⇒ ⇒ and its linker reads the archive the package's own
      # format is written in.
      "${ZIG:-zig}" cc "$source" -I"$pkg" -o "$program" \
        "${link_extra[@]+"${link_extra[@]}"}" \
        "${search[@]}" \
        "${load[@]}" \
        "${flags[@]}" "${plan_args[@]+"${plan_args[@]}"}" 2> "$work/link.log"
      ;;
    *)
      echo "  the link plan does not say how to link a $target package here" >&2
      return 1
      ;;
  esac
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

# **The symbols of a shared library** — the names without the version the
# file carries them under (`foo@@GLIBC_2.2.5` is `foo` to the linker).
#
# **Two tools** — the GNU one and the one in Apple's tools.

# **Who has what the linker wants, as a shared library** — the platform's
# own. The closure of libcurl (Kerberos, ICU, nghttp2, idn2, psl, brotli,
# zstd, zlib) is the platform's, and this is where it is found.
#
# **Only the ones the linker can ask for** — `libfoo.so`, not
# `libfoo.so.3`: the `-lfoo` the product's link uses needs the first.

# **The package has to link on its own** — a machine that has nothing but
# the package ⇒ ⇒ ⇒ so the harvest tries it ⇒ ⇒ ⇒ and what the linker says
# is missing is looked for among the archives around ⇒ ⇒ ⇒.
#
# **An archive is not the whole of a library** — brotli's decoder wants the
# common part, and nothing says so ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ the linker says it ⇒ ⇒ ⇒.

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

# **The SDK** — on macOS the linker reads the SDK's own stubs, and the
# Command Line Tools' SDK on some machines is broken ("tapi error: malformed
# file" and "unknown architecture arm64e.x1-macos") ⇒ ⇒ ⇒ and Xcode's is
# not ⇒ ⇒ ⇒ so Xcode's is the one that is used.
#
# **Only for the target's own platform** — a cross build carries its own
# headers (zig has the macOS ones) and has no SDK to point at.
if [[ "$target" == *apple* && "$(uname -s)" == "Darwin" ]]; then
  xcode_sdks="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs"
  if [[ -d "$xcode_sdks" ]]; then
    xcode_sdk="$(ls -d "$xcode_sdks"/MacOSX*.sdk 2>/dev/null | sort -V | tail -1)"
    if [[ -n "$xcode_sdk" ]]; then
      export SDKROOT="$xcode_sdk"
      echo "the SDK: $SDKROOT"
    fi
  fi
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
  # **The tools the runner set up** — the build used them (cl.exe comes
  # from the PATH) ⇒ ⇒ ⇒ so the archiver and the linker are taken from
  # there too ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ and Visual Studio's own list is the
  # fallback ⇒ ⇒ ⇒ (an older installation has the ARM64 **cross** tools
  # under HostX64, and those are not the ones the build used ⇒ ⇒ ⇒) ⇒ ⇒ ⇒.
  # **Its own name** — this is the top level of the script, not a
  # function, so there is no `local` here ⇒ ⇒ ⇒ and a loop variable named
  # `dir` would be the one every function below uses ⇒ ⇒ ⇒.
  msvc_dir=""
  for msvc_dir in $(echo "$PATH" | tr ':' '\n'); do
    if [[ -f "$msvc_dir/link.exe" && -f "$msvc_dir/lib.exe" ]]; then
      MSVC="$msvc_dir"
      break
    fi
  done
  if [[ -z "$MSVC" ]]; then
    vswhere="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    if [[ -x "$vswhere" ]]; then
      MSVC="$("$vswhere" -latest -products '*' -find "VC/Tools/MSVC/*/bin/Host*/$msvc_arch" 2>/dev/null | head -1)"
    fi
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
  # **The architecture of the tools** — the ones on the PATH are the ones the
  # runner set up, and they are not always the ones the target needs ⇒ ⇒ ⇒
  # (an ARM64 runner with the x64 tools builds x64 code under an ARM64 name
  # ⇒ ⇒ ⇒ and the link says "library machine type 'x64' conflicts with
  # target machine type 'ARM64'" ⇒ ⇒ ⇒) ⇒ ⇒ ⇒ so the path is read here ⇒
  # ⇒ ⇒ ⇒ ⇒ ⇒ and a wrong one is an error ⇒ ⇒ ⇒ ⇒ ⇒ ⇒.
  msvc_path="$(echo "$MSVC" | tr '\\' '/')"
  msvc_arch_of="$(basename "${msvc_path##*/}")"
  case "$(echo "$msvc_arch_of" | tr 'A-Z' 'a-z')" in
    arm64 | aarch64) msvc_arch_of="arm64" ;;
    x64 | amd64 | x86_64) msvc_arch_of="x64" ;;
  esac
  case "$msvc_arch_of" in
    "$msvc_arch") ;;
    *)
      echo "the MSVC tools are for another architecture: $MSVC (the target needs $msvc_arch)" >&2
      exit 1
      ;;
  esac
  triple="$(echo "$target" | tr '[:lower:]-' '[:upper:]_')"
  export "CARGO_TARGET_${triple}_LINKER=$MSVC/link.exe"
fi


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

# **The members of an archive** — the names, one per line.
#
# **The headers, read here** — the format is a header per member and the
# header says the name. Apple's `ar` reads Apple's archive and GNU's reads
# GNU's, and LLVM's reads both but **hides the symbol table** ⇒ ⇒ ⇒ so the
# member this check looks for (`__.SYMDEF`) would not be there ⇒ ⇒ ⇒ and the
# check would be about nothing.
archive_members() {
  local archive="$1"
  if ! command -v python3 >/dev/null 2>&1; then
    echo "there is no python3 to read the archive with" >&2
    return 1
  fi
  python3 - "$archive" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
if not data.startswith(b"!<arch>\n"):
    sys.exit(1)
pos = 8
while pos + 60 <= len(data):
    header = data[pos : pos + 60]
    name = header[0:16].decode("ascii", "replace").strip()
    try:
        size = int(header[48:58].decode("ascii", "replace").strip())
    except ValueError:
        break
    # **The long name** — Apple's format puts the name of a member whose name
    # does not fit in the header in the member's own data, and the header
    # says how long it is (`#1/12`); GNU's format puts those names in a
    # member of its own (`//`).
    if name.startswith("#1/"):
        length = int(name[3:])
        name = data[pos + 60 : pos + 60 + length].split(b"\0")[0].decode("ascii", "replace")
    print(name.strip())
    pos += 60 + size + (size % 2)
PY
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
#   6. **the archive is in the format the platform's linker reads**
#
# **The machine decides how much of it it can do** — a machine with the
# target's toolchain can *link* (steps 2, 4, 6); only the target's machine
# can *run* it (steps 3, 5). **The link plan** (`scripts/link-plan.tsv`) says
# which machine has the target's toolchain: a Linux machine links a macOS
# package with zig, a Mac links it with Apple's clang.
#
# **A step that was not done is not a step that passed.** The summary says
# how many of the six were done, and so does the exit code: `0` — all six
# passed, `1` — one of them failed, `2` — some of them were not done here.
check_package() {
  # **Its own name** — a function called below loops over directories under
  # the name `dir`, and a loop variable is the caller's variable until the
  # function returns.
  local package_dir="$1"
  local failed=0
  local done_steps=0
  local total_steps=6
  local notes=()
  # **The steps, as they came out** — the machine and the world can read
  # them: the manifest carries them, so a package that was checked halfway
  # says so.
  local step_ids=() step_status=() step_why=()

  # **What this machine can do** — link the target, or run it.
  local can_link="no" can_run="no"
  local arch_flags=() runner=""
  local plan plan_c plan_flags plan_probe
  if plan="$(link_plan_row "$target")"; then
    can_link="yes"
    IFS=$'\t' read -r plan_c plan_flags plan_probe <<< "$plan"
  else
    plan_c="" plan_flags="" plan_probe=""
  fi
  if [[ "$target" == "$host" ]]; then
    can_run="yes"
  elif [[ "${target#*-}" == "${host#*-}" && "$target" == *apple-darwin ]]; then
    # **The other architecture of this platform** — Rosetta runs it.
    can_run="yes"
    case "$target" in
      x86_64-apple-darwin) arch_flags=(-arch x86_64); runner="arch -x86_64" ;;
      aarch64-apple-darwin) arch_flags=(-arch arm64) ;;
    esac
  fi

  pass() {
    printf '  ok   %s\n' "$1"
    notes+=("ok   $1")
    step_ids+=("$2"); step_status+=("pass"); step_why+=("")
    done_steps=$((done_steps + 1))
  }
  fail() {
    printf '  FAIL %s\n' "$1" >&2
    notes+=("FAIL $1")
    step_ids+=("$2"); step_status+=("fail"); step_why+=("")
    failed=$((failed + 1))
  }
  skip() {
    printf '  --   %s\n' "$1"
    notes+=("--   $1")
    step_ids+=("$2"); step_status+=("skipped"); step_why+=("$3")
  }

  echo "=== the checklist"

  # **1. the package is whole**
  local missing=() file
  for file in version.txt features.txt link.txt link-search.txt duckdb.h; do
    [[ -f "$package_dir/$file" ]] || missing+=("$file")
  done
  local library="$package_dir/$(archive_name duckdb_static)"
  [[ -f "$library" ]] || missing+=("$(basename "$library")")
  if [[ ${#missing[@]} -eq 0 ]]; then
    pass "the package has every file a product needs" "files"
  else
    fail "the package is missing: ${missing[*]}" "files"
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

  # **2. the C probe links** — the **target's** toolchain does this (the link
  # plan says which), not the machine's own compiler.
  write_c_probe
  echo "--- the C probe"
  # **The architecture** — the other one of this platform, when the machine
  # has both (Rosetta runs the x86_64 one on an ARM64 Mac).
  link_extra=("${arch_flags[@]+"${arch_flags[@]}"}")
  if [[ "$can_link" != "yes" ]]; then
    skip "the C probe links — this machine has no toolchain for $target" "c-link" "no toolchain for $target here"
  elif [[ "$target" == *windows* ]]; then
    if link_trial_msvc "$work/verify.c" "$work/verify.exe"; then
      pass "the C probe links on its own" "c-link"
    else
      fail "the C probe does not link" "c-link"
    fi
  else
    if trial_link "$work/verify.c" "$work/verify"; then
      pass "the C probe links on its own" "c-link"
    else
      fail "the C probe does not link" "c-link"
    fi
  fi

  # **3. the C probe runs** — only the target's machine can run it.
  local program="verify"
  if [[ "$target" == *windows* ]]; then
    program="verify.exe"
  fi
  if [[ "$can_run" != "yes" ]]; then
    skip "the C probe runs — this machine is not a $target machine" "c-run" "run it on a $target machine"
  elif ( cd "$work" && $runner "$work/$program" "verify.parquet" > "$work/verify.log" 2>&1 ); then
    pass "the C probe writes a Parquet file and reads it back" "c-run"
  else
    fail "the C probe does not run" "c-run"
    sed 's/^/    /' "$work/verify.log" | tail -20 >&2
  fi

  # **4 and 5. the Rust probe** — the product's side. A C program is not it:
  # rustc puts a static library inside its own archive unless it is told not
  # to, so the link is not the same one. And the probe takes the network
  # away first, so that a Parquet file that appears says the extension is in
  # the library and not that it was fetched.
  #
  # **Build it, then run it** — one command does both today, and a machine
  # that cannot run the target cannot do the first half either. A Linux
  # machine that builds for macOS can link the probe (zig links it) and
  # cannot run it.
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
  if [[ "$target" != "$host" ]]; then
    probe_target=(--target "$target")
  fi
  # **The link environment** — the same one the product's own cross build
  # uses: the linker that reads the package's archive format, and the
  # framework stubs the product's Rust crates need.
  local probe_env=()
  if [[ "$plan_probe" == "zig" ]]; then
    local stubs="$repo/scripts/macos-frameworks"
    local triple dashed underscored
    triple="$(echo "$target" | tr '[:lower:]-' '[:upper:]_')"
    dashed="$(echo "$target" | tr '[:upper:]' '[:lower:]')"
    underscored="$(echo "$dashed" | tr '-' '_')"
    probe_env=(
      "CARGO_TARGET_${triple}_LINKER=$repo/scripts/zig-macos-linker.py"
      "ZIG_LINK_TARGET=$target"
      "RUSTFLAGS=-C link-arg=-F$stubs -C link-arg=-L$stubs -C link-arg=-lobjc"
    )
  fi
  local probe_built="no"
  if [[ "$can_link" != "yes" ]]; then
    skip "the Rust probe links — this machine has no toolchain for $target" "rust-link" "no toolchain for $target here"
  elif env DUCKDB_LIB_DIR="$probe_dir" DUCKDB_STATIC=1 \
      "${probe_env[@]+"${probe_env[@]}"}" \
      cargo build --quiet --manifest-path "$repo/scripts/package-probe/Cargo.toml" \
        "${probe_target[@]+"${probe_target[@]}"}" --target-dir "$work/probe-target" > "$work/probe.log" 2>&1; then
    pass "a Rust program links the package the way a product does" "rust-link"
    probe_built="yes"
  else
    fail "the Rust probe does not link" "rust-link"
    sed 's/^/    /' "$work/probe.log" | tail -20 >&2
  fi

  # **5. the Rust probe runs** — with nothing to download.
  local probe_bin="package-probe"
  if [[ "$target" == *windows* ]]; then
    probe_bin="package-probe.exe"
  fi
  # **Where the artifact is** — cargo puts a program that is built for
  # another target under that target's own directory, and one for the
  # machine's own target next to the rest.
  local probe_artifact="$work/probe-target/$target/debug/$probe_bin"
  if [[ ! -f "$probe_artifact" ]]; then
    probe_artifact="$work/probe-target/debug/$probe_bin"
  fi
  if [[ "$can_run" != "yes" ]]; then
    skip "the Rust probe runs — this machine is not a $target machine" "rust-run" "run it on a $target machine"
  elif [[ "$probe_built" != "yes" ]]; then
    skip "the Rust probe runs — it did not link" "rust-run" "the probe did not link"
  elif ( cd "$work" && PROBE_PACKAGE_DIR="$probe_dir" $runner "$probe_artifact" > "$work/probe-run.log" 2>&1 ); then
    pass "the Rust probe runs with nothing to download" "rust-run"
    sed 's/^/    /' "$work/probe-run.log" | tail -4
  else
    fail "the Rust probe does not work" "rust-run"
    sed 's/^/    /' "$work/probe-run.log" | tail -20 >&2
  fi

  # **6. the archive is in the format the platform's linker reads** — Apple's
  # linker refuses the GNU one ("multiple SYMDEF member files"), and rustc
  # refuses it too ("unknown cpu architecture" — it reads the members to work
  # out the dependencies).
  echo "--- the archive"
  local archive="$package_dir/$(archive_name duckdb_static)"
  if [[ "$target" == *windows* ]]; then
    skip "the archive is in the format the platform's linker reads — MSVC made it" "archive" "MSVC's own archive"
  elif [[ "$target" == *apple* ]]; then
    # **Apple's format** — the symbol table is the member `__.SYMDEF`, and
    # there is no long-name member; the GNU format has the symbol index `/`
    # and the long names `//`, and no `__.SYMDEF` at all.
    local members
    members="$(archive_members "$archive")"
    if [[ -z "$members" ]]; then
      fail "the archive cannot be read — its members are not known" "archive"
    elif printf '%s\n' "$members" | grep -q '^//'; then
      fail "the archive is in GNU's format — Apple's linker refuses it" "archive"
    elif printf '%s\n' "$members" | grep -q '__.SYMDEF'; then
      pass "the archive is in Apple's format" "archive"
    else
      fail "the archive has no symbol table member — it is not Apple's format" "archive"
    fi
  else
    pass "the archive is in the format the platform's linker reads" "archive"
  fi

  echo "=== the summary"
  for line in "${notes[@]}"; do echo "  $line"; done
  echo "  $done_steps of $total_steps steps done"
  if [[ $failed -gt 0 ]]; then
    echo "  $failed step(s) failed" >&2
  fi
  if [[ $done_steps -lt $total_steps ]]; then
    echo "  ⇒ not done here: run this command on a machine of $target for the rest" >&2
  fi

  # **The record** — what happened, in a form the manifest can carry. It goes
  # next to the package, so that it travels with it.
  local json="$out/checklist-$target.json"
  {
    printf '{\n'
    printf '  "target": "%s",\n' "$target"
    printf '  "machine": "%s",\n' "$(host_identity)"
    printf '  "done": %s,\n' "$done_steps"
    printf '  "of": %s,\n' "$total_steps"
    printf '  "steps": [\n'
    local i
    for i in "${!step_ids[@]}"; do
      [[ "$i" -gt 0 ]] && printf ',\n'
      printf '    {"step": "%s", "status": "%s"' "${step_ids[$i]}" "${step_status[$i]}"
      if [[ -n "${step_why[$i]}" ]]; then
        printf ', "why": "%s"' "${step_why[$i]}"
      fi
      printf '}'
    done
    printf '\n  ]\n}\n'
  } > "$json"
  echo "  the record: $json"

  if [[ $failed -gt 0 ]]; then
    return 1
  fi
  if [[ $done_steps -lt $total_steps ]]; then
    # **Not done is not passed** — the caller has to be able to tell.
    return 2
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
    target="$want"
  else
    # **The target** — the file name says it: duckdb-<version>-<target>.tar.xz
    local name
    name="$(basename "$tarball")"
    target="$(echo "$name" | sed -E 's/^duckdb-[0-9]+\.[0-9]+\.[0-9]+-//; s/\.tar\.xz$//')"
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
  rc=0
  verify_package "$target" || rc=$?
  exit "$rc"
fi

if [[ "$mode" == "check" ]]; then
  rc=0
  check_tarball "${3:?the package to check}" || rc=$?
  exit "$rc"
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
  for dir in "${RUSTUP_HOME:-$HOME/.rustup}"/toolchains/*/lib/rustlib/*/bin; do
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
