# AGENTS.md — dudb

**dudb** compiles DuckDB once per platform and publishes it, so that a product
can link the library instead of compiling it again. That compilation is 91% to
95% of a product's build (measured: 11.5 to 20.8 minutes per target in
sumimi's release CI, 2m24s on a 16-core Mac).

This file is the working agreement for that: how a package is built, **what it
has to pass before it is published**, and what a product may assume about it.

---

## The checklist

**One command, and a package that does not pass it is not published.**

```bash
# A package that was just built (the build runs it by itself).
./scripts/harvest-duckdb.sh out cc          # the amalgamation (the default)

# A package from a file (what you have after a build).
./scripts/harvest-duckdb.sh out check out/duckdb-2.0.1-aarch64-apple-darwin.tar.xz

# The package that was published (what a product will get).
./scripts/harvest-duckdb.sh out verify aarch64-apple-darwin
```

The steps, and what each one proves:

| | step | what it proves |
|---|---|---|
| 1 | **the package is whole** | every file a product needs is there: the library, the header, `version.txt`, `features.txt`, `link.txt`, `link-search.txt` |
| 2 | **the C probe links** | the package says what it needs (`link.txt`), and that is enough — nothing is missing and nothing is extra |
| 3 | **the C probe runs** | it writes a Parquet file and reads it back, and it installs and loads the extension that is *not* inside the library |
| 4 | **the Rust probe links** | **the product's side**: rustc puts a static library inside its own archive unless it is told not to, so a Rust link is not the C one |
| 5 | **the Rust probe runs** | **with the network taken away** (no auto-install, no auto-load, an empty extension directory) — so a Parquet file that appears says the extension is *in the library*, and not that it was fetched |
| 6 | **the archive is in the format the platform's linker reads** | Apple's linker refuses the GNU one ("multiple SYMDEF member files"), and rustc refuses it too ("unknown cpu architecture") |

**The machine decides how much of it it can do.** A machine with the
**target's** toolchain can *link* (steps 2, 4, 6); only the target's machine
can *run* it (steps 3, 5). **The link plan** (`scripts/link-plan.tsv`) says
which machine has the target's toolchain: a Linux machine links a macOS
package with **zig** (it carries the macOS headers, `libSystem.tbd` and its
own libc++), a Mac links it with Apple's clang, and a combination that is
not in the table is an **error** — never the machine's own compiler.

**A step that was not done is not a step that passed.** The summary says how
many of the six were done, and so does the exit code: `0` — all six passed,
`1` — one of them failed, `2` — some of them were not done here. The CI
reads `2` as "linked, not run" and says so in the warning and in the
manifest.

**Where each platform's checklist runs**

| platform | where | what runs there |
|---|---|---|
| Linux x86_64 | CI (`ubuntu-latest`), and a container | the whole checklist |
| Linux arm64 | CI (`ubuntu-24.04-arm`) | the whole checklist |
| Windows x86_64 / arm64 | CI (`windows-latest`, `windows-11-arm`) | the whole checklist |
| macOS arm64 / x86_64 | **a Mac** | the whole checklist — **both architectures**: a Mac builds for the other one of its own platform and Rosetta runs it |

The macOS packages are **cross-built on a Linux runner** (the macOS runners
are scarce — one waited thirteen hours for one) and there they are linked,
not run: the checklist's steps 1, 2, 4 and 6. The two running steps happen
on a Mac, with the same command. The package is published either way, and
the manifest says which steps were done where.

**The command is the same everywhere** — the target comes from the package's
name, and the machine works out what it can do with it.

**The rule about the product**: a product does not have to test the package
again. The Rust probe links it the way a product does, with the same rules, and
runs it with the network taken away. **When the product's link rules change,
the probe's change with them** — the probe's rules are copied from
sumimi's `prebuilt-duckdb` crate, and the checklist is what notices when they
drift apart.

### What the checklist does not prove

- **A query that works is not the same as the capability being in the library.**
  DuckDB downloads an extension it is missing, at run time, and then the query
  works. Step 5 takes the download away first.
- **The C probe is not the product's side.** A C program links the archive the
  way `cc` does; a product links it the way `rustc` does. That is why there
  are two probes.
- **The extension list is the library's own answer.** The probe compares what
  the package says (`features.txt`) with what the library says is compiled into
  it (`duckdb_extensions()`), and fails when they differ.
- **A library that is on the link line twice is a library linked twice.** rustc
  refuses to change the modifiers of a library it already has ("overriding
  linking modifiers from command line is not supported"), so a `link.txt` with
  a name in it twice does not link at all. The checklist is what finds that.

### When a step fails

- **the package does not link** — the linker's own words are printed. What is
  missing is either in the package or on the platform. **The linker is the
  target's** (the link plan) ⇒ ⇒ ⇒ so a failure here means the package is
  wrong, not that the machine used the wrong compiler.
- **the Rust probe does not work** — the probe's output is printed. Most often
  this is the product's link rules having moved (see above), and the fix is in
  `scripts/package-probe/build.rs`.
- **the extension list differs** — the package says one thing and the library
  another. The truth is the library's: `features.txt` is the package's claim.

---

## The build

**One way to build it**

- `cc` — the amalgamation the `duckdb` crate compiles. This is dudb's own
  build. `parquet`, `json` and `core_functions` are in it.

**There was a second way** — DuckDB's own build, with `httpfs` inside it. It
is gone: it cannot be cross-compiled to macOS (cmake needs a macOS toolchain,
and the archive it made was a Linux one in Apple's format), nobody asked for
it, and it was the only thing that needed the framework and the closure
machinery that broke the packaging. The product fetches the extension it
needs at run time, which is what it did before.

**The compiler is the platform's own** — the library has to match the platform
the official extensions are built with (libc++ on macOS, libstdc++ on Linux,
MSVC on Windows), or an extension that loads at run time will crash the
process.

**The rules the packages follow**

- **xz**, never zip.
- **Under 20 MB**.
- **No debug information** — a bug is found through the logs, not through
  symbols. (On Windows the archive of the amalgamation is a gigabyte with the
  debug records in it; `llvm-strip` is how they come out.)
- **The archive is in the format the platform's linker reads** — Apple's linker
  refuses the GNU format's long-name member ("multiple SYMDEF member files"),
  so the Apple archives are written with LLVM's archiver.

**The traps we paid for**

- **Git Bash's `link.exe`** — in `shell: bash` on a Windows runner, `link.exe`
  resolves to GNU's `link`, and every build script fails to link. Do not add an
  `msvc-dev-cmd` step to a job that runs cargo in bash; the release workflow
  has neither, and it builds.
- **The architecture of the MSVC tools** — `Host*/arm64` and the `arch` of
  `msvc-dev-cmd` have to match the target, or an ARM64 runner builds x64 code
  under an ARM64 name.
- **The fingerprint in the directory name** — cargo watches the *directory* it
  is given, not the file inside it. A product that stages the package in a
  directory whose name does not carry the package's hash does not relink when
  the package changes.
- **A Mac whose Command Line Tools SDK is broken** — the linker says
  "tapi error: malformed file" and "unknown architecture arm64e". Xcode's own
  SDK is the way around it:
  `SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.sdk`.

---

## The publishing

- **The release tag is the DuckDB version** (`duckdb-2.0.1`), and the trigger
  is the lock file: the DuckDB version moves when the lock file moves.
- **The package names** are `duckdb-<version>-<target>.tar.xz`.
- **The crate** (`dudb` on crates.io) is published by its own workflow, with
  OIDC: cargo cannot speak OIDC itself, so `rust-lang/crates-io-auth-action`
  exchanges the runner's identity for a short-lived token and hands it to
  cargo as `CARGO_REGISTRY_TOKEN`. An **empty** token is worse than none —
  cargo says "please provide a non-empty token" and stops.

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
| `scripts/harvest-duckdb.sh` | compiles DuckDB, packages it, and runs the checklist |
| `scripts/package-probe/` | the Rust probe — a program that links the package the way a product does |
| `.github/workflows/prebuilt.yml` | builds the packages (and checks them) |
| `.github/workflows/ci.yml` | the tests, and the checklist on the published packages |
| `.github/workflows/publish-crates.yml` | the crate on crates.io |
