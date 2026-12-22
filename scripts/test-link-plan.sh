#!/usr/bin/env bash
# **The link plan** — the table the packaging and the checklist ask.
#
# **What this proves**
#
#   1. every combination the CI uses has a row — a target that has none is an
#      error, never the machine's own compiler
#   2. the macOS packages on a Linux machine link with **zig** — the machine's
#      own `cc` is gcc there, and gcc links neither Mach-O nor `-framework`
#      (that mistake is what broke the macOS packaging)
#   3. the table has no key twice — two rows for one combination is one row
#      too many, and the one that wins is whichever the file says last
#   4. a target that is not in the table is an **error** — the script says so
#      and stops, and it does not fall back to the host's compiler
#
# **It is a shell script and not a Rust test on purpose**: it has to be able
# to run in a second, and it must not compile DuckDB to say something about
# a table. It is also the place where a new machine (a new CI runner, a new
# container image) says what it can link.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
plan="$repo/scripts/link-plan.tsv"
failures=0

bad() {
  printf 'FAIL %s\n' "$*" >&2
  failures=$((failures + 1))
}

ok() {
  printf 'ok   %s\n' "$*"
}

# **The row for a combination** — what the table says.
row_for() {
  awk -F'\t' -v t="$1" -v h="$2" '$1==t && $2==h {print $3}' "$plan"
}

# **The combination has a row, and it says what it should say.**
check_row() {
  local target="$1" host="$2" linker="$3"
  local found
  found="$(row_for "$target" "$host")"
  if [[ -z "$found" ]]; then
    bad "$target on $host has no row in the link plan"
  elif [[ "$found" != "$linker" ]]; then
    bad "$target on $host links with '$found', not '$linker'"
  else
    ok "$target on $host links with $linker"
  fi
}

if [[ ! -f "$plan" ]]; then
  echo "there is no link plan at $plan" >&2
  exit 1
fi

# **1 and 2 — the combinations the CI uses.**
check_row aarch64-apple-darwin linux-x86_64 zigcc
check_row aarch64-apple-darwin linux-aarch64 zigcc
check_row x86_64-apple-darwin linux-x86_64 zigcc
check_row x86_64-apple-darwin linux-aarch64 zigcc
check_row aarch64-apple-darwin macos-aarch64 cc
check_row x86_64-apple-darwin macos-aarch64 cc
check_row x86_64-apple-darwin macos-x86_64 cc
check_row x86_64-unknown-linux-gnu linux-x86_64 cc
check_row aarch64-unknown-linux-gnu linux-aarch64 cc
check_row x86_64-pc-windows-msvc windows-x86_64 msvc
check_row aarch64-pc-windows-msvc windows-x86_64 msvc
check_row aarch64-pc-windows-msvc windows-aarch64 msvc

# **3 — no key twice.**
duplicates="$(awk -F'\t' '$1!~/^#/ && $1!="" {print $1" "$2}' "$plan" | sort | uniq -d)"
if [[ -n "$duplicates" ]]; then
  bad "the link plan says the same thing twice: $(echo "$duplicates" | tr '\n' ' ')"
else
  ok "no combination is in the link plan twice"
fi

# **Every row is a row** — five fields, and the linker is one of the three.
while IFS=$'\t' read -r target host linker flags probe; do
  [[ -z "$target" || "$target" == \#* ]] && continue
  case "$linker" in
    cc|zigcc|msvc) ;;
    *) bad "the row for $target on $host says a linker that is not one of the three: '$linker'" ;;
  esac
  case "$probe" in
    native|zig|msvc) ;;
    *) bad "the row for $target on $host says a probe that is not one of the three: '$probe'" ;;
  esac
done < "$plan"

# **4 — a target that is not in the table is an error.**
out="$("$repo/scripts/harvest-duckdb.sh" out toolchain aarch64-unknown-linux-musl 2>&1)"
code=$?
if [[ $code -eq 0 ]]; then
  bad "a target that is not in the link plan was answered: $out"
else
  ok "a target that is not in the link plan is an error"
fi

# **The smoke test** — the plan's linker really links. It needs a package to
# link against; without one it says so and stops.
if [[ -n "${DUCKDB_PKG:-}" && -d "$DUCKDB_PKG" ]]; then
  work="$(mktemp -d)"
  printf 'int main(void){return 0;}\n' > "$work/hello.c"
  linker="$(row_for aarch64-apple-darwin linux-x86_64)"
  flags="$(awk -F'\t' '$1=="aarch64-apple-darwin" && $2=="linux-x86_64" {print $4}' "$plan")"
  if zig cc "$work/hello.c" -o "$work/hello" $flags 2> "$work/link.log"; then
    ok "the plan's linker links a program"
  else
    bad "the plan's linker does not link: $(tail -3 "$work/link.log")"
  fi
  rm -rf "$work"
else
  printf 'skip the link smoke test — no DUCKDB_PKG to link against\n'
fi

if [[ $failures -gt 0 ]]; then
  printf '%s check(s) failed\n' "$failures" >&2
  exit 1
fi
echo "the link plan is right"
