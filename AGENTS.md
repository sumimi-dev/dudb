# AGENTS.md — dudb

**dudb** is a DuckDB distribution for AI agents: DuckDB is the engine, and
dudb is the part that makes it usable by a program rather than by a person —
a linter that reads a query's plan, a validator that runs sqllogictest files,
a data generator driven by Lua, an HTTP door for a web app, and an MCP server.

This file is the working agreement for that.

---

## The DuckDB it links

**Two ways, and they are exclusive.**

| feature | what it does | how long |
|---|---|---|
| `duckdb-static` (the default) | compiles the amalgamation here — the `bundled` feature of the `duckdb` crate | minutes, most of them in the C++ of DuckDB |
| `duckdb-prebuilt` | links the DuckDB that **duckdbx** compiled and published | seconds |

- **Both at once is an error.** `build.rs` stops the build: two DuckDB
  libraries on one link line is not a program.
- **The default is the one that works on a machine with nothing but a
  compiler** — `cargo install dudb` gives one self-contained binary. The
  releases are built with the prebuilt one.
- **The DuckDB version is pinned** (`=1.20001.0`): the package that is linked
  has to be the DuckDB the bindings are for.

**The packaging is not here.** It is in
**[duckdbx](https://github.com/sumimi-dev/duckdbx)** — the engine, compiled
once per target, checked, and published, for anybody who builds on top of
DuckDB. This repository is a consumer of it.

**What a consumer needs to link it**

```bash
export DUCKDB_LIB_DIR="$(duckdbx fetch --target x86_64-unknown-linux-gnu)"
export DUCKDB_STATIC=1
cargo build --release --no-default-features --features duckdb-prebuilt
```

- **`DUCKDB_LIB_DIR` has to be set before cargo starts** — the bindings crate
  reads it in its own build script, and a build script cannot set an
  environment variable for another crate's build script.
- **The crate has to be used.** `src/lib.rs` has `use duckdb as _;` — the
  link instructions travel with the rlib, and a library that is not linked
  carries nothing. **The dependency is called `duckdb`** and the package
  behind it is `duckdbx` ⇒ ⇒ ⇒ so using DuckDB and linking the engine are
  one act, and there is no crate to forget ⇒ ⇒ ⇒.
- **An example is its own crate** — it does not use the package's library
  unless it says so ⇒ ⇒ ⇒ so it is the shape that does not get the link
  instructions ⇒ ⇒ ⇒ `examples/duckdb.rs` is that shape, and `cargo test
  --all` builds it on every platform ⇒ ⇒ ⇒.

---

## The unsigned extensions

**The engine can open an extension and call into it.** That ability is in the
engine, and the DuckDB that duckdbx publishes carries it — the package's own
check loads the official extension from the disk, with the network taken away.

**The official extensions are signed**, so they load without a setting. An
extension an operator built themselves arrives as a file, and it is not
signed ⇒ ⇒ ⇒ DuckDB refuses it unless `allow_unsigned_extensions` is given
**when the database is opened** (a later `SET` is refused: "Cannot change
allow_unsigned_extensions setting while database is running") ⇒ ⇒ ⇒.

**So the switch reaches the open call** ⇒ ⇒ ⇒ and every command opens its
database in one place (`db::open`) ⇒ ⇒ ⇒ so the switch is in one place too
⇒ ⇒ ⇒.

| shape | what it is |
|---|---|
| `--allow-unsigned-extensions` | the flag; off by default; the operator says it out loud, once |
| `DUCKDB_ALLOW_UNSIGNED_EXTENSIONS=1` | the same switch for a service that has no place for flags |

**And the refusal names the way out.** DuckDB's own message says that
unsigned extensions are disabled by configuration, and it does not say how to
turn that on ⇒ ⇒ ⇒ an operator who named a file on their own disk should not
have to read the source to find out ⇒ ⇒ ⇒.

---

## The upgrade

**The layer above is [duckdbx](https://github.com/sumimi-dev/duckdbx)** — it
compiles the engine and publishes it. **An upgrade of the DuckDB version is
therefore not this repository's work first** ⇒ ⇒ ⇒ it is duckdbx's ⇒ ⇒ ⇒ and
this repository moves after it ⇒ ⇒ ⇒.

| # | what | why |
| --- | --- | --- |
| 1 | **duckdbx pins the new DuckDB** and compiles it once per target | the package and the bindings have to be the same DuckDB ⇒ ⇒ ⇒ and the build script checks it |
| 2 | **duckdbx publishes the six targets** — all of them or none | half a release is a release nobody can use |
| 3 | **`cargo update -p duckdbx` here** | **the dependency is a git one ⇒ ⇒ ⇒ it is pinned to a commit ⇒ ⇒ ⇒ so a new duckdbx does not arrive until this says so** |
| 4 | **`duckdbx fetch` again** | the package on the disk is the old one ⇒ ⇒ ⇒ and the build stops and says so |
| 5 | **the six binaries are built and measured** | the limit is on the compressed product ⇒ ⇒ ⇒ 20 MB (Windows 25 MB) ⇒ ⇒ ⇒ and only measuring macOS is not enough |

⇒ ⇒ ⇒ **the drill walks all five on one machine** ⇒ ⇒ ⇒
`duckdbx/scripts/test-upgrade-drill.sh` ⇒ ⇒ ⇒ — it compiles the engine, serves
it from that machine, takes it here and in `sumimi`, links it, runs it, and
measures it ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒ ⇒.

⇒ ⇒ ⇒ **and the guard** ⇒ ⇒ ⇒ a package that is not the DuckDB the lock file
says **stops the build** ⇒ ⇒ ⇒ with the message that says what to do ⇒ ⇒ ⇒.

---

## The traps we paid for

- **`/OPT:NOICF` on Windows** — MSVC folds identical code (`/OPT:ICF`, on by
  default in a release link); with the prebuilt DuckDB two functions end up at
  one address and the process dies in `DBConfig`'s constructor with an access
  violation. `/OPT:NOREF` does not help; turning the folding off does.
  **It is said in `build.rs`**, because this package owns the binary: a
  `cargo:rustc-link-arg` from a dependency never reaches the final link.
- **Git Bash's `link.exe`** — in `shell: bash` on a Windows runner, `link.exe`
  resolves to GNU's `link`, and every build script fails to link. Do not add an
  `msvc-dev-cmd` step to a job that runs cargo in bash.
- **The architecture of the MSVC tools** — `Host*/arm64` and the `arch` of
  `msvc-dev-cmd` have to match the target, or an ARM64 runner builds x64 code
  under an ARM64 name.
- **The macOS binaries are cross-built** — with zig, on a Linux machine. The
  macOS runners are scarce (one waited thirteen hours for one). The result
  cannot be run there: it is checked on a Mac.
- **A Mac whose Command Line Tools SDK is broken** — the linker says
  "tapi error: malformed file" and "unknown architecture arm64e". Xcode's own
  SDK is the way around it:
  `SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.sdk`.

---

## The publishing

- **The crate** (`dudb` on crates.io) is published by its own workflow, with
  OIDC: cargo cannot speak OIDC itself, so `rust-lang/crates-io-auth-action`
  exchanges the runner's identity for a short-lived token and hands it to
  cargo as `CARGO_REGISTRY_TOKEN`. An **empty** token is worse than none —
  cargo says "please provide a non-empty token" and stops.
- **The binaries** are built by `release.yml`, and they take the DuckDB from
  duckdbx. **There is no fallback** — a release that quietly compiled its own
  DuckDB is not the release that was meant.

---

## The tests

```bash
cargo test --all
```

The suite runs in CI on Linux and on Windows; on macOS it runs on a Mac (the
macOS runners are scarce). The tests are in `tests/`: the commands
(`commands.rs`), the two doors — HTTP and MCP (`doors.rs`), the library
(`library.rs`), and what is compiled into the build (`extensions.rs`).

**The extension test takes the network away first** (no auto-install, no
auto-load, an empty extension directory), because a query that works proves
nothing about the library: DuckDB fetches the extension it is missing.

---

## The layout

| | |
|---|---|
| `src/` | the library and the binary: `db`, `gen`, `lint`, `mcp`, `output`, `serve`, `sql`, `validate` |
| `build.rs` | the two DuckDB builds are exclusive, and the Windows link needs `/OPT:NOICF` |
| **layer 0's** `scripts/macos-cross-build.sh` | the macOS binaries, cross-built with zig ⇒ ⇒ ⇒ **it lives in `duckdbx`** (the repository that owns the engine) ⇒ ⇒ ⇒ ⇒⇒⇒ **⇒ ⇒ ⇒ and the framework stubs are beside it** (not one byte of Apple's SDK is in any of these repositories) ⇒⇒⇒ |
| `.github/workflows/ci.yml` | the tests |
| `.github/workflows/release.yml` | the binaries |
| `.github/workflows/publish-crates.yml` | the crate on crates.io |
