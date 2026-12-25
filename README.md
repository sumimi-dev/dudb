# dudb

[简体中文](README.zh-CN.md) | English

A DuckDB distribution for AI agents.

DuckDB is the engine; this is the part that makes it usable by a program
rather than by a person: a linter that reads a query's plan, a validator that
runs sqllogictest files, a data generator driven by Lua, an HTTP door for a web
app, and an MCP server.

The binary is called `dudb`.

## Install

```sh
cargo install dudb
```

DuckDB 2.0 is linked in, so the binary is one self-contained file: copy it and
run it. (Building it takes a while the first time, because DuckDB is compiled
from source.)

### Building it with the DuckDB that is already compiled

`cargo install dudb` compiles DuckDB from source, and that is most of the
build's time. The releases do not: they link the DuckDB that
[duckdbx](https://github.com/sumimi-dev/duckdbx) compiled once per target and
published.

```sh
cargo install duckdbx-cli
export DUCKDB_LIB_DIR="$(duckdbx fetch --target x86_64-unknown-linux-gnu)"
export DUCKDB_STATIC=1
cargo build --release --no-default-features --features duckdb-prebuilt
```

**Both variables are needed**, and each one that is missing has its own
error:

| missing | what the build says |
| --- | --- |
| `DUCKDB_LIB_DIR` | `DUCKDB_LIB_DIR is not set …` — the build script stops and names the variable |
| `DUCKDB_STATIC` | `ld: library 'duckdb' not found` (Apple) · `unable to find library -lduckdb` (lld) · `cannot open input file 'duckdb.lib'` (MSVC) |

**When the link fails**, the table of what every linker says is in
[duckdbx's README](https://github.com/sumimi-dev/duckdbx#when-the-link-fails).

## Use

```sh
dudb --db analytics.duckdb sql "SELECT country, count(*) FROM events GROUP BY 1"
dudb --db analytics.duckdb lint "SELECT * FROM events JOIN sessions USING (id)"
dudb validate tests/events.slt
dudb gen script.lua --out events.parquet
dudb --db analytics.duckdb serve --port 8787
dudb --db analytics.duckdb mcp
```

### Running a query

`dudb sql` prints a table by default, and `--format json` or `--format jsonl`
when a program is reading it. `--json` gives the whole answer as one object,
with the rows, the row count and how long it took.

```sh
dudb --json sql "SELECT 1 AS one, 'two' AS two"
```

```json
{
  "columns": ["one", "two"],
  "rows": [{ "one": 1, "two": "two" }],
  "row_count": 1,
  "elapsed_ms": 0.4
}
```

### Linting a query

`dudb lint` asks DuckDB for the plan and says what is expensive about it: a
table read with no filter, a join with nothing to join on, a sort of every
row. It exits with 1 when something is an error rather than a warning, so it
can sit in a pipeline.

```sh
dudb lint "SELECT * FROM a, b"
```

```
  error  cartesian-product      joins two tables without a condition, so every row meets every row
```

### Validating queries

`dudb validate` runs sqllogictest files: `statement ok`, `statement error`,
and `query` with the expected rows after a `----` line. The sort modes
`rowsort` and `valuesort` are understood.

```
statement ok
CREATE TABLE t (a INT, b TEXT);

query IT rowsort
SELECT a, b FROM t;

----
1  one
2  two
```

### Generating data

`dudb gen` runs a Lua script. The script calls `emit{...}` once per row; the
columns are either declared by the script or worked out from the first row.

```lua
columns = { id = "BIGINT", country = "VARCHAR" }

for i = 1, 1000 do
  emit { id = i, country = "US" }
end
```

```sh
dudb gen script.lua --out events.parquet
```

### Extensions

```sh
dudb ext install httpfs
dudb ext list
```

The engine can open an extension and call into it — that ability is in the
engine, and the DuckDB that [duckdbx](https://github.com/sumimi-dev/duckdbx)
publishes carries it (the package's own check loads one, with the network
taken away). The official extensions are **signed**, so they load without a
setting; an extension you built yourself is not, and it needs
`allow_unsigned_extensions` **when the database is opened** — a later `SET`
is refused.

```sh
dudb --allow-unsigned-extensions sql "LOAD '/path/to/thing.duckdb_extension'"
# or, for a service that has no place for flags:
DUCKDB_ALLOW_UNSIGNED_EXTENSIONS=1 dudb sql "LOAD '/path/to/thing.duckdb_extension'"
```

The switch is off by default, and it changes nothing for the official
extensions. When an unsigned extension is refused, dudb says how to load it
anyway — DuckDB's own message does not.

### Serving and speaking MCP

`dudb serve` opens an HTTP door with a JSON API: `GET /health`, `GET /tables`,
`GET /schema`, `POST /query` and `POST /lint`. The web app that draws the
charts is a separate project; this is only the door it knocks on.

`dudb mcp` speaks MCP over stdin and stdout, with three tools: `sql`, `lint`
and `tables`. It is the same tool set a person would use from the shell, so an
agent and a human read the same database the same way.

## Release

The version lives in `Cargo.toml`. To cut a release:

```sh
# bump the version, then:
git tag v0.1.0
git push origin v0.1.0
```

GitHub Actions then publishes the crate to crates.io, builds the binaries for
macOS, Linux and Windows, and puts them in a GitHub release.

**The binaries take the DuckDB that
[duckdbx](https://github.com/sumimi-dev/duckdbx) published** — compiled
there once per target, and checked there before it is published. The
releases do not compile DuckDB themselves, and there is no fallback: a
release that quietly compiled its own engine would not be the release that
was meant.

## License

Apache-2.0. See [LICENSE](LICENSE).
