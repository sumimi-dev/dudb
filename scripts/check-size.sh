#!/usr/bin/env bash
# **How big may this binary be?** — the check, in the product's own build.
#
# The ruler is duckdbx's: the same limits that the package's own check uses
# (`scripts/size-limits.tsv` there). **One table, one number** — the engine's
# floor and the product's ceiling have to be the same ruler, or the ladder
# means nothing.
#
#   scripts/check-size.sh <binary> <target>
#
# **Over the line is a failure.** A number that is only written down is a
# to-do, and a to-do is not a gate.
set -euo pipefail

binary="${1:?usage: check-size.sh <binary> <target>}"
target="${2:?usage: check-size.sh <binary> <target>}"

# **The table** — from duckdbx, which owns it.
table="$(mktemp)"
trap 'rm -f "$table"' EXIT
# **Two doors, because one of them has been down** — the raw file on
# githubusercontent answered 503 to a job that had nothing else wrong
# (measured), and a job that is red because a CDN is red is a job that
# teaches nothing. The API is the same file on another service.
fetched="no"
for url in \
  "https://raw.githubusercontent.com/sumimi-dev/duckdbx/main/scripts/size-limits.tsv" \
  "https://api.github.com/repos/sumimi-dev/duckdbx/contents/scripts/size-limits.tsv"; do
  if curl -fsSL --http1.1 --retry 3 --retry-all-errors --connect-timeout 30 --max-time 120 \
    -H "Accept: application/vnd.github.raw" "$url" > "$table" 2>/dev/null && [ -s "$table" ]; then
    fetched="yes"
    break
  fi
done
if [ "$fetched" != "yes" ]; then
  echo "the size limits could not be read — neither door answered" >&2
  exit 1
fi

limit="$(awk -F'\t' -v want="$target" '!/^#/ && $1 == want { print $2 }' "$table")"
if [[ -z "$limit" ]]; then
  echo "there is no size limit for $target — the table has to cover every target" >&2
  exit 1
fi

# **Compressed the way a release package is compressed** — xz, the same level.
size="$(xz -6 -c "$binary" | wc -c | tr -d ' ')"
echo "the binary: $size bytes compressed (the limit is $limit)"

if [[ "$size" -gt "$limit" ]]; then
  echo "the binary is over the limit" >&2
  exit 1
fi
echo "the binary is under the limit"
